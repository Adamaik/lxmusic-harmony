/**
 * 心动模式 · 落盘基础设施
 *
 * 画像与候选池是两个文件、两套版本号，共用这里的「原子写 + 写锁」：
 *
 *   1. **原子写**：先写 `<file>.tmp`，`fsync` 之后 `rename` 到正式文件。
 *      强杀（force-stop）只可能留下一个半截的 `.tmp`，正式文件要么是上一版、要么是新版，
 *      不会出现「0 字节的 heart_profile.json / heart_cache.ndjson」。
 *      旧实现直接 TRUNC 后在原文件上写，进程在写入中途被杀就得到一个空文件 ——
 *      真机上表现为「画像全没了」「没有拉取到歌曲」。
 *
 *   2. **写锁**：`HeartWriteGate` 把并发写排成一条链。候选池落盘是分片的（每 100 首让出
 *      一次事件循环），两个刷新同时跑时，旧实现会让两份写交错在同一份文件里，
 *      得到一半新一半旧的行。串行化之后「后一次写覆盖前一次」，语义明确。
 *
 * 本文件只碰 `@kit.CoreFileKit`，不 import 任何 heart 业务模块，方便单测替换。
 */

import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'HeartFile';

/** 临时文件的固定后缀：`.tmp` 永远不是正式数据，读到它说明上次写没走完 */
export function tmpPathOf(path: string): string {
  return `${path}.tmp`;
}

/**
 * 读文本；文件不存在 / 读失败 / 空文件都返回空串（调用方按「没有数据」处理）
 *
 * 画像与候选池的读取都必须是「读不到就重来」，而不是抛异常把整条链路打断。
 */
export function readTextOrEmpty(path: string): string {
  try {
    if (path.length === 0 || !fs.accessSync(path)) {
      return '';
    }
    const text: string = fs.readTextSync(path);
    return text === undefined ? '' : text;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read failed %{public}s: %{public}s', path, JSON.stringify(e));
    return '';
  }
}

/**
 * 原子写文本：tmp → fsync → rename
 *
 * 同步实现：整个函数没有 await，在 JS 单线程里本身就是一次不可分割的写；
 * 跨任务的并发由 {@link HeartWriteGate} 负责。
 *
 * @returns 是否真的写成功（失败只记日志，不抛）
 */
export function writeTextAtomic(path: string, text: string): boolean {
  if (path.length === 0) {
    return false;
  }
  const tmp: string = tmpPathOf(path);
  try {
    const handle = fs.openSync(tmp, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(handle.fd, text);
      // 必须 fsync：否则 rename 之后掉电/强杀仍可能留下空文件（页缓存没落盘）
      fs.fsyncSync(handle.fd);
    } finally {
      fs.closeSync(handle);
    }
    fs.renameSync(tmp, path);
    return true;
  } catch (e) {
    try {
      if (fs.accessSync(tmp)) {
        fs.unlinkSync(tmp);
      }
    } catch (ignored) {
      // tmp 删不掉不影响主流程：下次写会覆盖它
    }
    hilog.warn(DOMAIN, TAG, 'atomic write failed %{public}s: %{public}s', path, JSON.stringify(e));
    return false;
  }
}

/** 删除文件（不存在不算错） */
export function removeFileIfExists(path: string): void {
  try {
    if (path.length > 0 && fs.accessSync(path)) {
      fs.unlinkSync(path);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'remove failed %{public}s: %{public}s', path, JSON.stringify(e));
  }
}

/**
 * 写锁：把异步写排成一条链，后到的等前一个跑完
 *
 * 用法：
 *   gate.run(async () => { ...写文件... });
 *
 * 注意：任务的异常不会打断链条（链条上挂的是 catch 之后的 Promise），调用方拿到的
 * 是自己那一次的 Promise，可以单独 catch。
 */
export class HeartWriteGate {
  private chain: Promise<void> = Promise.resolve();
  private busy: boolean = false;

  get pending(): boolean {
    return this.busy;
  }

  run(task: () => Promise<void>): Promise<void> {
    this.busy = true;
    const next: Promise<void> = this.chain.then((): Promise<void> => {
      return task();
    });
    this.chain = next.then((): void => {
      this.busy = false;
    }).catch((): void => {
      this.busy = false;
    });
    return next;
  }
}
