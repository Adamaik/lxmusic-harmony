/**
 * 心动模式 · 耗时埋点
 *
 * 只做一件事：按 checkpoint 记时间，最后打**一行**汇总，方便对着日志看每一步花了多久。
 * 之所以单独抽一个类，是因为这些节点会散落在 HeartRadio / HeartPool / PlaySession 里，
 * 每处各自 `Date.now()` 再拼字符串，很快就没法比较了。
 *
 * 用法：
 *   const trace = HeartTrace.begin('启动建池');
 *   trace.mark('画像');
 *   ...
 *   trace.mark('召回');
 *   trace.end();   // → HeartTrace: 启动建池 总 5820ms｜画像 12ms｜召回 5120ms｜清洗 3ms
 *
 * 没调 `end()` 也不会漏：下一次 `begin()` 会把旧的打出来（标注「未收尾」）。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'HeartTrace';

export class HeartTrace {
  private name: string = '';
  private startedAt: number = 0;
  private lastAt: number = 0;
  private marks: string[] = [];
  private notes: string[] = [];

  /**
   * 开始（或复用）一条埋点
   *
   * 允许嵌套：`启动预热` 里会调 `refresh()`，后者也想打点。如果各自 begin，
   * 前者会被后者「未收尾」掉，日志里就看不到预热那行了。
   * 所以这里复用当前未收尾的 trace，并把 created 置 false —— 谁创建谁负责 end()。
   */
  static begin(name: string): HeartTrace {
    if (HeartTrace.current !== null) {
      HeartTrace.current.created = false;
      return HeartTrace.current;
    }
    const trace: HeartTrace = new HeartTrace();
    trace.name = name;
    trace.created = true;
    trace.startedAt = Date.now();
    trace.lastAt = trace.startedAt;
    HeartTrace.current = trace;
    return trace;
  }

  /** 是否由本次 begin 创建（只有创建者负责 end） */
  created: boolean = false;

  private static current: HeartTrace | null = null;

  /** 打一个节点：距上一个节点多久 */
  mark(label: string): void {
    const now: number = Date.now();
    const cost: number = now - this.lastAt;
    this.lastAt = now;
    this.marks.push(label + ' ' + String(cost) + 'ms');
  }

  /** 记一笔非耗时信息（条数、来源数之类），最后一起打出来 */
  note(text: string): void {
    this.notes.push(text);
  }

  /** 收尾并打日志；`suffix` 用来标注异常收尾（比如「未收尾」） */
  end(suffix: string = ''): void {
    if (this.startedAt === 0) {
      return;
    }
    const total: number = Date.now() - this.startedAt;
    let line: string = this.name + ' 总 ' + String(total) + 'ms';
    for (const part of this.marks) {
      line += '｜' + part;
    }
    if (this.notes.length > 0) {
      line += '｜' + this.notes.join('，');
    }
    if (suffix.length > 0) {
      line += '｜' + suffix;
    }
    hilog.info(DOMAIN, TAG, '%{public}s', line);
    this.startedAt = 0;
    if (HeartTrace.current === this) {
      HeartTrace.current = null;
    }
  }

  /** 还没收尾的那个（新 begin 时用来补打） */
  static pending(): HeartTrace | null {
    return HeartTrace.current;
  }
}
