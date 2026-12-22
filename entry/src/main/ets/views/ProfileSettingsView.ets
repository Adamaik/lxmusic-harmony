/**
 * 画像与关键词（设置 → 心动模式 → 画像与关键词）
 *
 * 从「心动模式」主页面点进来，只留**建立画像与查看**这一件事：
 *   ① 歌单建立画像  ② 画像关键词查看 / 单条删除  ③ 画像自述  ④ 口味体检按钮。
 * 关键词更新策略（A/B/C）、统计窗口、画像可视化、云端模型配置都挪到「高级设置」页。
 */

import { hilog } from '@kit.PerformanceAnalysisKit';
import { PlaySession, SongItem, songFromSearch } from '../core/player/PlaySession';
import { sharedHeartRadio } from '../core/heart/HeartRadio';
import { getPlaylistDetail, LxListDetail, PLATFORM_NAMES } from '../core/music/MusicList';
import { LxMusicInfo } from '../core/music/MusicSearch';
import { cloudChat, CloudKeywordConfig } from '../core/ai/CloudKeywords';
import { KeywordPlay, KeywordProfileSummary, KeywordSelection, summarizeKeywordProfile,
  buildKeywordPrompt, parseKeywordResponse, buildKeywordCandidates, composeKeywordSelection,
  KeywordCandidate, buildKeywordSystemPrompt } from '../core/ai/KeywordPrompt';
import { TagStore } from '../core/tag/TagStore';
import { HeartSettings } from '../core/heart/HeartSettings';
import { ProfileService } from '../core/heart/ProfileService';
import { describeConditions, parseDescConditions } from '../core/heart/DescConditions';
import { TasteCheckup, TasteTrend } from '../core/history/TasteCheckup';
import { LocalLibrary } from '../core/sync/LocalLibrary';
import { fromLxMusicInfo } from '../core/sync/SyncConvert';
import { HintText } from '../ui/SettingWidgets';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';

const DOMAIN: number = 0x0001;

/** 一次建立画像最多吸收多少首（多了会把画像冲平，也拖慢建库） */
const PROFILE_IMPORT_MAX: number = 300;

/** 待导入的一张歌单：平台 + 裸 id / 分享链接 */
class PendingPlaylist {
  platform: string;
  id: string;

  constructor(platform: string, id: string) {
    this.platform = platform;
    this.id = id;
  }
}

/** 本机可用来建立画像的一份歌单 */
class LocalPlaylistOption {
  key: string = '';
  name: string = '';
  count: number = 0;
  songs: SongItem[] = [];

  constructor(key: string, name: string, songs: SongItem[]) {
    this.key = key;
    this.name = name;
    this.songs = songs;
    this.count = songs.length;
  }
}

@Component
export struct ProfileSettingsView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;

  @State importPlatform: string = 'tx';
  @State useCloudAnalyze: boolean = false;
  @State tidText: string = '';
  @State busy: boolean = false;
  @State message: string = '';
  @State lastImportText: string = '';

  @State tasteCheckup: boolean = true;
  /** 用户手写的画像描述 */
  @State profileDesc: string = '';
  /** 自述解析出的条件（界面展示：如「古风偏柔情」） */
  @State descConditions: string[] = [];
  /** 当前用户词（可单条删除）+ 云端词个数 + 上次被替换掉的旧词 */
  @State userWords: string[] = [];
  @State cloudCount: number = 0;
  @State replacedWords: string[] = [];
  @State checkupText: string = '';
  /** 系统读出来的画像（只读展示） */
  @State profileReadout: string = '';

  aboutToAppear(): void {
    const hs = HeartSettings.getInstance();
    const profile = ProfileService.getInstance();
    this.tasteCheckup = hs.tasteCheckupEnabled();
    // 自述与关键词属于画像数据（heart_profile.json），不再从设置里读
    this.profileDesc = profile.description();
    this.descConditions = describeConditions(parseDescConditions(this.profileDesc));
    this.profileReadout = sharedHeartRadio().describeProfile();
    const last: number = hs.lastImportTid();
    if (last > 0) {
      this.tidText = String(last);
      this.lastImportText = '上次导入：' + last + '（' + hs.lastImportCount() + ' 首）';
    }
    const kw = profile.keywordState();
    this.userWords = kw.user;
    this.cloudCount = kw.cloud.length;
    const stats = profile.statsRef();
    this.replacedWords = stats.lastReplacedWords;
    const words: string[] = kw.user;
    if (words.length > 0) {
      this.message = '当前画像关键词 ' + words.length + ' 个：' + words.join('、');
    }
    this.loadLocalLists();
  }

  private loadLocalLists(): void {
    try {
      const data = LocalLibrary.getInstance().listData();
      const out: LocalPlaylistOption[] = [];
      if (data.loveList !== undefined && data.loveList.length > 0) {
        const songs: SongItem[] = [];
        for (const info of data.loveList) {
          songs.push(fromLxMusicInfo(info));
        }
        out.push(new LocalPlaylistOption('love', '收藏', songs));
      }
      if (data.defaultList !== undefined && data.defaultList.length > 0) {
        const songs: SongItem[] = [];
        for (const info of data.defaultList) {
          songs.push(fromLxMusicInfo(info));
        }
        out.push(new LocalPlaylistOption('default', '试听列表', songs));
      }
      for (const list of data.userList) {
        const songs: SongItem[] = [];
        for (const info of list.list) {
          songs.push(fromLxMusicInfo(info));
        }
        out.push(new LocalPlaylistOption(list.id, list.name, songs));
      }
      this.localLists = out;
    } catch (e) {
      hilog.warn(DOMAIN, 'ProfileSettings', '读取本机歌单失败：%{public}s', String(e));
    }
  }

  private isLocalChecked(key: string): boolean {
    return this.localSelected.indexOf(key) >= 0;
  }

  private toggleLocal(key: string): void {
    const idx: number = this.localSelected.indexOf(key);
    if (idx >= 0) {
      this.localSelected.splice(idx, 1);
    } else {
      this.localSelected.push(key);
    }
    this.localSelected = this.localSelected.slice();
  }

  /** 待导入的歌单：同一个平台可以加多张，也可以跨平台混着加 */
  @State pending: PendingPlaylist[] = [];
  @State localLists: LocalPlaylistOption[] = [];
  @State localSelected: string[] = [];

  /** 把当前「平台 + 输入框」加进待导入列表（同一张不会重复加） */
  private addPending(): void {
    const id: string = this.tidText.trim();
    if (id.length === 0) {
      this.message = '先填歌单 ID / 链接，再点「添加」';
      return;
    }
    for (const item of this.pending) {
      if (item.platform === this.importPlatform && item.id === id) {
        this.message = '这张已经在列表里了';
        return;
      }
    }
    this.pending.push(new PendingPlaylist(this.importPlatform, id));
    this.tidText = '';
    this.message = '已添加：' + PLATFORM_NAMES[this.importPlatform] + ' ' + id
      + '（待导入 ' + this.pending.length + ' 张）';
  }

  /** 从待导入列表里去掉一张 */
  private removePending(index: number): void {
    if (index < 0 || index >= this.pending.length) {
      return;
    }
    const removed: PendingPlaylist = this.pending[index];
    this.pending.splice(index, 1);
    // 移除后必须把下方提示一起刷新：之前它一直停在「已添加…（待导入 3 张）」
    const label: string = PLATFORM_NAMES[removed.platform] + ' ' + removed.id;
    this.message = this.pending.length > 0
      ? ('已移除：' + label + '（还剩 ' + this.pending.length + ' 张待导入）')
      : ('已移除：' + label + '（列表已空，先添加歌单）');
  }

  /**
   * 把列表里的歌单**全部拉完**，再一次性更新画像（可选：最后一次云端分析）
   *
   * 为什么先攒后建：
   *   1. 逐张 ingest 会把口味向量按「歌单顺序」带偏，最后一张权重最大；
   *   2. 云端分析要的是**合并后的整体样本**，一张一张分析既贵又不准。
   * 所以这里是「全部拉取 → 去重合并 → 一次灌入 → 一次云端分析」。
   */
  private async importAll(): Promise<void> {
    if (this.busy) {
      return;
    }
    if (this.pending.length === 0 && this.localSelected.length === 0) {
      this.message = '外部歌单和本机歌单都还是空的：至少选一张';
      return;
    }
    this.busy = true;
    const quality: string = PlaySession.getInstance().quality;
    const merged: SongItem[] = [];
    const seen: Set<string> = new Set<string>();
    const okList: string[] = [];
    const failList: string[] = [];
    try {
      for (let i = 0; i < this.pending.length; i++) {
        const ref: PendingPlaylist = this.pending[i];
        this.message = '正在拉取 ' + (i + 1) + '/' + this.pending.length + '：'
          + PLATFORM_NAMES[ref.platform] + ' ' + ref.id + '…';
        try {
          const detail: LxListDetail = await getPlaylistDetail(ref.platform, ref.id, 1);
          const infos: LxMusicInfo[] = detail.list;
          if (infos.length === 0) {
            failList.push(PLATFORM_NAMES[ref.platform] + ' ' + ref.id + '（空）');
            continue;
          }
          let added: number = 0;
          for (const info of infos) {
            const item: SongItem = songFromSearch(info, quality);
            // 跨平台同一首歌的 id 不同，这里按「歌名+歌手」去重
            const key: string = (item.name.trim() + '|' + item.singer.trim()).toLowerCase();
            if (seen.has(key)) {
              continue;
            }
            seen.add(key);
            merged.push(item);
            added += 1;
            if (merged.length >= PROFILE_IMPORT_MAX) {
              break;
            }
          }
          okList.push(PLATFORM_NAMES[ref.platform] + ' ' + ref.id + '（+' + added + '）');
          if (merged.length >= PROFILE_IMPORT_MAX) {
            break;
          }
        } catch (e) {
          failList.push(PLATFORM_NAMES[ref.platform] + ' ' + ref.id + '（失败）');
        }
      }
      // 本机歌单（收藏 / 试听列表 / 自建）与外部歌单一起合并去重
      for (const list of this.localLists) {
        if (!this.isLocalChecked(list.key)) {
          continue;
        }
        for (const song of list.songs) {
          if (merged.length >= PROFILE_IMPORT_MAX) {
            break;
          }
          const key: string = (song.name.trim() + '|' + song.singer.trim()).toLowerCase();
          if (seen.has(key)) {
            continue;
          }
          seen.add(key);
          merged.push(song);
        }
        if (merged.length >= PROFILE_IMPORT_MAX) {
          break;
        }
      }
      if (merged.length === 0) {
        this.message = '一张都没拿到歌：' + failList.join('、');
        return;
      }
      // 一次性灌入：单首权重仍用 0.3，但总条数有上限，避免几百首把画像冲平
      const count: number = sharedHeartRadio().ingestTaste(merged, 0.3);
      HeartSettings.getInstance().setLastImport(0, count);
      this.lastImportText = '上次导入：外部 ' + this.pending.length + ' 张 / 本机 '
        + this.localSelected.length + ' 份，共 ' + count + ' 首';
      this.message = '画像已更新：' + count + ' 首（来自 ' + okList.length + ' 张歌单）'
        + (failList.length > 0 ? '\n未成功：' + failList.join('、') : '');
      if (this.useCloudAnalyze) {
        const words: string[] = await this.analyzeWithCloud(merged);
        if (words.length > 0) {
          ProfileService.getInstance().setUserKeywords(words, Date.now());
          this.message = '画像已建立：' + count + ' 首 + 云端关键词 ' + words.length + ' 个\n'
            + words.join('、');
        }
      }
    } finally {
      this.busy = false;
    }
  }

  /**
   * 把歌单里的歌名/歌手发给云端模型，总结出这张歌单的口味词
   *
   * 与「关键词来源=云端」不同：那条每次建池都跑；这里只在建立画像时跑一次，
   * 产物是这张歌单的固定风格词，优先级最高（见 HeartRadio.ensureAiKeywords）。
   */
  private async analyzeWithCloud(infos: SongItem[]): Promise<string[]> {
    const cfg: CloudKeywordConfig = new CloudKeywordConfig();
    cfg.baseUrl = HeartSettings.getInstance().cloudBase();
    cfg.apiKey = HeartSettings.getInstance().cloudKey();
    cfg.model = HeartSettings.getInstance().cloudModel();
    const genMode: string = HeartSettings.getInstance().keywordGenMode();
    const hasCloud: boolean = cfg.baseUrl.trim().length > 0 && cfg.apiKey.trim().length > 0;
    const sample: string[] = [];
    for (let i = 0; i < infos.length && i < 20; i++) {
      sample.push(infos[i].name + ' - ' + infos[i].singer);
    }
    // 把这张歌单的曲目按标签汇总成画像；没打上标签时仍把曲目样本给模型作参考。
    const plays: KeywordPlay[] = [];
    for (const info of infos) {
      if (plays.length >= 300) {
        break;
      }
      const tags: string[] = TagStore.getInstance().getLoose(info.name, info.singer);
      plays.push(new KeywordPlay(0, info.name, info.singer, tags));
    }
    const profile: KeywordProfileSummary = summarizeKeywordProfile(plays, 0, '', '首（导入歌单）');
    let hasEvidence: boolean = false;
    for (const dp of profile.dims) {
      if (dp.longWords.length > 0) {
        hasEvidence = true;
        break;
      }
    }
    const extra: string = '歌单曲目样本（仅帮助判断，不要输出歌名/歌手）：\n' + sample.join('\n');
    const candidates: KeywordCandidate[] = buildKeywordCandidates(profile);
    const ruleSelection: KeywordSelection = composeKeywordSelection(profile, candidates);
    let selection: KeywordSelection = ruleSelection;
    if (genMode !== 'rule' && hasCloud) {
      const prompt: string = buildKeywordPrompt(profile, extra, candidates);
      const systemPrompt: string = buildKeywordSystemPrompt();
      const startedAt: number = Date.now();
      try {
        const text: string = await cloudChat(cfg, prompt, 'playlist-analysis', '', systemPrompt);
        const modelSel: KeywordSelection = parseKeywordResponse(text, profile, hasEvidence, candidates);
        if (modelSel.keywords.length > 0) {
          selection = modelSel;
        }
      } catch (e) {
        hilog.warn(DOMAIN, 'ProfileSettings', '歌单分析模型失败，降级规则候选');
      }
      hilog.info(DOMAIN, 'ProfileSettings', '歌单分析：%{public}d 首样本，%{public}dms，得到 %{public}d 个词',
        sample.length, Date.now() - startedAt, selection.keywords.length);
    } else if (!hasCloud && genMode !== 'rule') {
      this.message += '\n云端未配置：本次先用规则候选；可去「云端模型配置」填 Key';
    }
    return selection.keywords;
  }

  /** 单条删除一个用户词（下一次建池生效） */
  private removeWord(word: string): void {
    const next: string[] = [];
    for (const w of this.userWords) {
      if (w !== word) {
        next.push(w);
      }
    }
    ProfileService.getInstance().setUserKeywords(next, Date.now());
    this.userWords = next;
    this.message = '已移除「' + word + '」（下一次建池生效）';
  }

  /** 口味体检：当前 Top1 占比 + 与上期的变化 */
  private refreshCheckup(): void {
    const trend: TasteTrend = TasteCheckup.getInstance().refresh();
    const pct = (v: number): number => Math.round(v * 100);
    const sign = (d: number): string => (d > 0 ? '+' + d : String(d));
    const lines: string[] = [];
    lines.push('样本 ' + trend.current.sample + ' 首');
    if (trend.current.styleName.length > 0) {
      lines.push('风格 Top1 ' + trend.current.styleName + ' ' + pct(trend.current.styleShare) + '%'
        + (trend.hasBaseline ? '（比上期 ' + sign(trend.styleDelta) + '）' : ''));
    }
    if (trend.current.moodName.length > 0) {
      lines.push('情绪 Top1 ' + trend.current.moodName + ' ' + pct(trend.current.moodShare) + '%'
        + (trend.hasBaseline ? '（比上期 ' + sign(trend.moodDelta) + '）' : ''));
    }
    lines.push('艺人 Top1 ' + (trend.current.artistName.length > 0 ? trend.current.artistName : '—')
      + ' ' + pct(trend.current.artistShare) + '%'
      + (trend.hasBaseline ? '（比上期 ' + sign(trend.artistDelta) + '）' : '')
      + '，共 ' + trend.current.artistCount + ' 位艺人');
    if (!trend.hasBaseline) {
      lines.push('已记录本期为基线；下次体检就能看到变化。');
    }
    this.checkupText = lines.join('\n');
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Column().height(this.topInset + 6).width('100%')

        // ---- 建立画像 ----
        Column({ space: 10 }) {
          Text('可以加多张：同平台多张、跨平台混着加都行')
            .fontSize(13)
            .fontColor(C_TEXT_WEAK)
            .width('100%')
            .textAlign(TextAlign.Start)
          Row({ space: 8 }) {
            ForEach(['tx', 'wy', 'kw', 'kg'], (key: string) => {
              Text(PLATFORM_NAMES[key])
                .fontSize(13)
                .fontColor(this.importPlatform === key ? Color.White : C_TEXT)
                .backgroundColor(this.importPlatform === key ? C_RED : C_BG)
                .borderRadius(14)
                .padding({ left: 14, right: 14, top: 6, bottom: 6 })
                .onClick(() => {
                  this.importPlatform = key;
                })
            }, (key: string) => 'implat_' + key)
          }
          .width('100%')
          .justifyContent(FlexAlign.Start)
          Row({ space: 8 }) {
            TextInput({ placeholder: '歌单 ID 或整条分享链接', text: this.tidText })
              .height(42)
              .fontSize(14)
              .borderRadius(10)
              .backgroundColor(C_BG)
              .layoutWeight(1)
              .onChange((value: string) => {
                this.tidText = value;
              })
            Button('添加')
              .height(42)
              .fontSize(14)
              .fontColor(Color.White)
              .backgroundColor(C_RED)
              .borderRadius(10)
              .enabled(!this.busy)
              .onClick(() => {
                this.addPending();
              })
          }
          .width('100%')
          if (this.pending.length > 0) {
            Column({ space: 6 }) {
              ForEach(this.pending, (item: PendingPlaylist, index: number) => {
                Row({ space: 8 }) {
                  Text(PLATFORM_NAMES[item.platform])
                    .fontSize(11)
                    .fontColor(Color.White)
                    .backgroundColor(C_RED)
                    .borderRadius(8)
                    .padding({ left: 8, right: 8, top: 2, bottom: 2 })
                  Text(item.id)
                    .fontSize(12)
                    .fontColor(C_TEXT)
                    .layoutWeight(1)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text('移除')
                    .fontSize(12)
                    .fontColor(C_TEXT_WEAK)
                    .onClick(() => {
                      this.removePending(index);
                    })
                }
                .width('100%')
                .padding({ left: 10, right: 10, top: 8, bottom: 8 })
                .borderRadius(8)
                .backgroundColor(C_BG)
              }, (item: PendingPlaylist, index: number) => 'pend_' + index + '_' + item.platform + item.id)
            }
            .width('100%')
          }
          if (this.localLists.length > 0) {
            Text('本机歌单（可多选）')
              .fontSize(13)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
            Column({ space: 6 }) {
              ForEach(this.localLists, (list: LocalPlaylistOption) => {
                Row({ space: 8 }) {
                  Text(this.isLocalChecked(list.key) ? '☑' : '☐')
                    .fontSize(16)
                    .fontColor(this.isLocalChecked(list.key) ? C_RED : C_TEXT_WEAK)
                  Text(list.name)
                    .fontSize(13)
                    .fontColor(C_TEXT)
                    .layoutWeight(1)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(String(list.count) + ' 首')
                    .fontSize(12)
                    .fontColor(C_TEXT_WEAK)
                }
                .width('100%')
                .padding({ left: 10, right: 10, top: 8, bottom: 8 })
                .borderRadius(8)
                .backgroundColor(C_BG)
                .onClick(() => {
                  this.toggleLocal(list.key);
                })
              }, (list: LocalPlaylistOption) => 'local_' + list.key + '_' + String(this.isLocalChecked(list.key)))
            }
            .width('100%')
          }
          if (this.lastImportText.length > 0) {
            Text(this.lastImportText)
              .fontSize(12)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
          }
          Row({ space: 8 }) {
            Toggle({ type: ToggleType.Checkbox, isOn: this.useCloudAnalyze })
              .onChange((on: boolean) => {
                this.useCloudAnalyze = on;
              })
            Text('全部导入后，用云端模型分析合并结果')
              .fontSize(14)
              .fontColor(C_TEXT)
            Blank()
          }
          .width('100%')
          HintText({
            text: '勾选后：等所有歌单都拉完，把合并去重后的样本（前 30 首）一次性发给云端模型，'
              + '让它输出受控维度的单词（每词带维度 / 来源 / 权重），组合检索由下游完成。'
              + '只调一次模型，不会每张歌单各调一次。'
              + '\n需先在「云端模型配置」填 Key；不勾选则只更新口味向量。',
          })
          Button(this.busy ? '正在导入…' : ('建立画像（外部 ' + this.pending.length + ' 张 / 本机 '
            + this.localSelected.length + ' 份）'))
            .width('100%')
            .height(42)
            .fontSize(15)
            .fontColor(Color.White)
            .backgroundColor(C_RED)
            .borderRadius(10)
            .enabled(!this.busy && (this.pending.length > 0 || this.localSelected.length > 0))
            .onClick(() => {
              void this.importAll();
            })
          if (this.message.length > 0) {
            Text(this.message)
              .fontSize(12)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
          }
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // ---- 画像关键词（来源 + 单条删除）与口味体检 ----
        Column({ space: 10 }) {
          Text('画像关键词')
            .fontSize(15)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          if (this.userWords.length === 0 && this.cloudCount === 0) {
            Text('还没有关键词：导入歌单或等云端生成')
              .fontSize(12.5)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
          }
          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(this.userWords, (word: string) => {
              Row({ space: 4 }) {
                Text(word)
                  .fontSize(12)
                  .fontColor(C_TEXT)
                Text('×')
                  .fontSize(13)
                  .fontColor(C_TEXT_WEAK)
              }
              .padding({ left: 10, right: 10, top: 5, bottom: 5 })
              .margin({ right: 6, bottom: 6 })
              .borderRadius(12)
              .backgroundColor(C_BG)
              .onClick(() => {
                this.removeWord(word);
              })
            }, (word: string) => 'kw_' + word)
            if (this.cloudCount > 0) {
              Text('云端词 ' + this.cloudCount + ' 个')
                .fontSize(12)
                .fontColor(C_TEXT_WEAK)
                .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                .margin({ right: 6, bottom: 6 })
                .borderRadius(12)
                .backgroundColor(C_BG)
            }
          }
          .width('100%')
          HintText({
            text: '点词右上角的 × 删除这一条（下一次建池生效）。带「云端词」的是模型生成、跟着画像同步的那一类。',
          })
          if (this.replacedWords.length > 0) {
            Text('上次整批替换掉的旧词：' + this.replacedWords.slice(0, 8).join('、'))
              .fontSize(12)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
          }
          Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
          Text('口味体检')
            .fontSize(15)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          if (this.checkupText.length > 0) {
            Text(this.checkupText)
              .fontSize(12.5)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
              .lineHeight(18)
          }
          if (this.tasteCheckup) {
            Button('体检一次')
              .width('100%')
              .height(38)
              .fontSize(13)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.refreshCheckup();
              })
          }
          HintText({
            text: '看的是最近 300 首：风格 / 情绪 / 艺人的 Top1 占比，以及比上一次体检的变化。'
              + '长期使用后如果 Top1 一路走高，说明口味越推越窄；'
              + '「允许口味体检」开关与探索护栏都在「高级设置」里。',
          })
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // ---- 用户画像描述 ----
        Column({ space: 10 }) {
          Text('用户画像描述')
            .fontSize(15)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          Text(this.profileReadout)
            .fontSize(13)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
            .lineHeight(19)
          HintText({
            text: '上面这行是系统从你的收听记录里读出来的（只读）。'
              + '下面你可以自己补一句「我喜欢什么」——它会跟着画像一起送去生成召回词，'
              + '冷启动或口味跑偏时特别有用。留空则只用行为数据。',
          })
          if (this.descConditions.length > 0) {
            Text('已解析条件：' + this.descConditions.join('；'))
              .fontSize(12)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
          }
          TextArea({ placeholder: '例如：喜欢古风和国风女声，晚上跑步时听说唱，不要电音', text: this.profileDesc })
            .height(76)
            .fontSize(13)
            .borderRadius(10)
            .backgroundColor(C_BG)
            .onChange((value: string) => {
              this.profileDesc = value;
            })
          Row({ space: 8 }) {
            Button('保存描述')
              .height(38)
              .fontSize(13)
              .fontColor(Color.White)
              .backgroundColor(C_RED)
              .borderRadius(10)
              .onClick(() => {
                ProfileService.getInstance().setDescription(this.profileDesc);
                this.descConditions = describeConditions(parseDescConditions(this.profileDesc));
                this.profileReadout = sharedHeartRadio().describeProfile();
                this.message = '画像描述已保存（' + this.profileDesc.length + ' 字）';
              })
            Button('刷新读数')
              .height(38)
              .fontSize(13)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .onClick(() => {
                this.profileReadout = sharedHeartRadio().describeProfile();
              })
            Blank()
          }
          .width('100%')
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        Column().height(this.bottomInset + 20).width('100%')
      }
      .width('100%')
      .padding({ left: 12, right: 12, top: 8 })
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
    .backgroundColor('#F4F4F6')
  }

}
