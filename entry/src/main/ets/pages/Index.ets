import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { appendCategoryPreset, contentCategory, isWallpaperCategory, matchCategory, parseCategories,
  REVIEW_CATEGORY, TRASH_CATEGORY } from './CategoryRules';
import { LocalPhotoScene } from './LocalPhotoScene';
import { readPhoto } from './LocalPhotoText';
import { LocalTextSemantic } from './LocalTextSemantic';
import { findScreenshots, PhotoRow, PhotoRows } from './PhotoBatch';
import { PhotoBackground } from './PhotoBackground';
import { photoDisplayName } from './PhotoExport';
import { ExistingAlbums } from './ExistingAlbums';

const INITIAL_CATEGORIES: string = '信息\n知识\n动漫壁纸\n表情包';
const BATCH_LIMIT: number = 999;
const TRASH_PERMISSION: Permissions = 'ohos.permission.WRITE_IMAGEVIDEO';
const ALBUM_READ_PERMISSION: Permissions = 'ohos.permission.READ_IMAGEVIDEO';
const FEEDBACK_URL: string = 'https://github.com/PeachSu-34/HarmonyPhotoSort/issues';
const STORE_DETAIL: string = 'appgallery.huawei.com/app/detail?id=cn.photosort.harmonyalbumprobe';
const IMAGE_PRESETS: string[] = ['真人', '风景', '动漫', '表情包', '课堂笔记', '动漫壁纸',
  '宠物', '美食', '花草植物', '交通工具', '城市建筑'];
const TEXT_PRESETS: string[] = ['信息', '重要信息', '知识', '票据账单', '订单物流', '课表', '聊天截图', '车票行程'];
const GROUP_DOTS: string[] = ['#2BB39A', '#5B8DEF', '#F29E4C', '#B27CEB', '#E86A92', '#3FB5D9', '#8BBF4A'];
const STEP_LABELS: string[] = ['选图', '设分类', '整理归档'];

class PhotoGroup {
  readonly name: string;
  readonly uris: string[];
  constructor(name: string, uris: string[]) {
    this.name = name;
    this.uris = uris;
  }
}

class RegroupUndo {
  readonly groups: PhotoGroup[];
  readonly hints: Map<string, string>;
  readonly anchor: string;

  constructor(groups: PhotoGroup[], hints: Map<string, string>, anchor: string) {
    this.groups = groups;
    this.hints = hints;
    this.anchor = anchor;
  }
}

@Component
struct PhotoPreviewSlide {
  uri: string = '';
  @State private failed: boolean = false;

  build() {
    Stack() {
      if (this.failed) {
        Text('无法加载这张照片。 (｡•́︿•̀｡)').fontColor('#DDDDDD').fontSize(16)
      } else {
        Image(this.uri)
          .width('100%').height('100%').objectFit(ImageFit.Contain)
          .syncLoad(false).draggable(false).accessibilityText('照片预览')
          .onError(() => { this.failed = true; })
      }
    }
    .width('100%').height('100%')
  }
}

@Component
struct ClassificationRunner {
  @Prop done: number;
  @Prop total: number;
  @Prop @Watch('finishChanged') finished: boolean = false;
  @State private trackWidth: number = 0;
  @State private celebrating: boolean = false;
  @State private sweep: number = -30;

  private finishChanged(): void {
    if (this.finished) {
      this.celebrating = true;
      this.sweep = -30;
      this.getUIContext().animateTo({ duration: 1000, curve: Curve.Linear }, () => {
        this.sweep = this.trackWidth + 30;
      });
    } else {
      this.celebrating = false;
      this.sweep = -30;
    }
  }

  build() {
    Column() {
      Row() {
        if (this.finished && !this.celebrating) {
          Image($r('app.media.runner_finish_4')).width(62).height(62)
        } else {
          ImageAnimator().images(this.finished ? [
            { src: $r('app.media.runner_finish_1'), duration: 250 },
            { src: $r('app.media.runner_finish_2'), duration: 400 },
            { src: $r('app.media.runner_finish_4'), duration: 350 }
          ] : [
            { src: $r('app.media.runner_run_1') },
            { src: $r('app.media.runner_run_2') },
            { src: $r('app.media.runner_run_3') },
            { src: $r('app.media.runner_run_4') }
          ])
            .width(62).height(62).duration(this.finished ? 1000 : 600)
            .iterations(this.finished ? 1 : -1).state(AnimationStatus.Running)
            .fillMode(FillMode.Forwards)
            .onFinish(() => { if (this.finished) { this.celebrating = false; } })
        }
      }
      .translate({ x: Math.max(0, this.trackWidth - 62) *
        (this.finished ? 1 : Math.min(1, this.done / Math.max(1, this.total))) })
      .animation({ duration: 240, curve: Curve.EaseOut }).accessibilityLevel('no')
      Stack({ alignContent: Alignment.Start }) {
        Progress({ value: this.finished ? this.total : this.done, total: Math.max(1, this.total),
          type: ProgressType.Linear })
          .width('100%').color($r('app.color.accent')).backgroundColor($r('app.color.step_idle'))
          .style({ strokeWidth: 8, strokeRadius: 4 })
        if (this.finished && this.celebrating) {
          Row({ space: 4 }) {
            ForEach([0, 1, 2], (index: number) => {
              Column().width(3).height(14).backgroundColor('#B8F4D5').rotate({ angle: 28 })
            })
          }.translate({ x: this.sweep }).accessibilityLevel('no')
        }
      }.height(8).borderRadius(4).clip(true).width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start)
      .onAreaChange((_oldArea, area) => { this.trackWidth = Number(area.width); })
  }
}

@Entry
@Component
struct Index {
  @StorageProp('photoSortSmokeStatus') private smokeStatus: string = '';
  @State private selectedUris: string[] = [];
  @State private categoryInput: string = INITIAL_CATEGORIES;
  @State private status: string = '先用系统选图器选一批照片。 (｡•̀ᴗ-)✧';
  @State private groups: PhotoGroup[] = [];
  @State private photoHints: Map<string, string> = new Map<string, string>();
  @State private regroupHistory: RegroupUndo[] = [];
  @State private albumReadUnavailable: boolean = false;
  @State private albumWriteUnavailable: boolean = false;
  @State private archiving: boolean = false;
  @State private archiveDone: number = 0;
  @State private archiveTotal: number = 0;
  @State private archiveStage: string = '';
  @State private busy: boolean = false;
  @State private progressDone: number = 0;
  @State private classifying: boolean = false;
  @State private classificationFinished: boolean = false;
  @State private previewPosition: number = 0;
  @State private previewTotal: number = 0;
  @State private previewVisible: boolean = false;
  @State private resultsVisible: boolean = true;
  private previewRows: PhotoRows = new PhotoRows();
  private previewStart: number = 0;
  private revealRequest: number = 0;
  @State private movingUri: string = '';
  @State private selectionGroup: string = '';
  @State private checkedUris: string[] = [];
  @State private albumSheetVisible: boolean = false;
  @State private archiveGroup: string = '';
  @State private albumNames: string[] = [];
  @State private noWritableAlbums: boolean = false;
  @State private albumTargets: Map<string, string> = new Map<string, string>();
  private albums: photoAccessHelper.Album[] = [];
  private readonly existingAlbums: ExistingAlbums = new ExistingAlbums();
  @State private needsTrashPermission: boolean = false;
  @State private needsAlbumReadPermission: boolean = false;
  @State private archivedBannerCount: number = 0;
  @State private moveDeleteNoticeCount: number = 0;
  @State private feedback: string = '';
  @State private heroShown: boolean = false;
  private feedbackTimer: number = -1;
  private permissionSettingsPending: Permissions | undefined = undefined;
  private rows: PhotoRows = new PhotoRows();
  private listScroller: Scroller = new Scroller();
  private anchorRequest: number = 0;

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  onPageShow(): void {
    this.refreshAlbumPermissionState();
  }

  private async openProjectFeedback(): Promise<void> {
    try {
      await this.context().openLink(FEEDBACK_URL, { appLinkingOnly: false, hideFailureTipDialog: true });
    } catch (_error) {
      try {
        await this.context().startAbility({
          action: 'ohos.want.action.viewData',
          entities: ['entity.system.browsable'],
          uri: FEEDBACK_URL
        });
        return;
      } catch (_browserError) {
        // Display the address if the device has no available browser.
      }
      this.getUIContext().showAlertDialog({
        title: '暂时打不开 GitHub',
        message: '可以在浏览器打开这个地址。 (´• ω •`)\n' + FEEDBACK_URL,
        confirm: { value: '知道了', action: () => {} }
      });
    }
  }

  private async openMarketFeedback(): Promise<void> {
    const context = this.context();
    try {
      await context.startAbility({
        action: 'ohos.want.action.appdetail',
        uri: 'store://' + STORE_DETAIL + '&action=write-review'
      });
    } catch (_error) {
      try {
        await context.openLink('https://' + STORE_DETAIL, { appLinkingOnly: false, hideFailureTipDialog: true });
      } catch (_fallbackError) {
        this.showFeedback('暂时打不开应用市场，可以搜索「分图匣」，在详情页发表评论。 (｡•́ᴗ•̀)');
      }
    }
  }

  private async openGallery(instruction: string): Promise<void> {
    this.status = instruction;
    try {
      await this.context().startAbility({
        bundleName: 'com.huawei.hmos.photos',
        abilityName: 'com.huawei.hmos.photos.MainAbility'
      });
    } catch (_error) {
      this.showFeedback('请手动打开系统图库。' + instruction + ' (•́‿•̀)');
    }
  }

  private async choosePhotos(append: boolean = false): Promise<void> {
    this.busy = true;
    try {
      const options = new photoAccessHelper.PhotoSelectOptions();
      options.MIMEType = photoAccessHelper.PhotoViewMIMETypes.IMAGE_TYPE;
      options.maxSelectNumber = Math.min(500, BATCH_LIMIT - (append ? this.selectedUris.length : 0));
      const result = await new photoAccessHelper.PhotoViewPicker().select(options);
      if (result.photoUris.length > 0) {
        this.revealRequest++;
        this.resultsVisible = true;
        const picked = Array.from(new Set((append ? this.selectedUris : []).concat(result.photoUris))).slice(0, BATCH_LIMIT);
        this.getUIContext().animateTo({ duration: 170, curve: Curve.EaseOut }, () => {
          this.selectedUris = picked;
          this.groups = [];
          this.classificationFinished = false;
          this.regroupHistory = [];
          this.clearSelection();
          this.refreshRows();
          this.photoHints = new Map<string, string>();
          this.status = '已选 ' + picked.length + ' / ' + BATCH_LIMIT + ' 张。 (๑•̀ㅂ•́)و✧';
        });
      }
    } catch (error) {
      this.showError('选图', error as BusinessError);
    } finally {
      this.busy = false;
    }
  }

  private async classify(): Promise<void> {
    this.busy = true;
    try {
      const rules = parseCategories(this.categoryInput);
      this.classificationFinished = false;
      this.progressDone = 0;
      this.revealRequest++;
      this.classifying = true;
      this.status = '正在离线分类。 (ง •̀_•́)ง';
      PhotoBackground.begin();
      const scene = new LocalPhotoScene(rules);
      const semantic = new LocalTextSemantic(rules);
      const gifCategory = contentCategory(rules, 'reaction');
      const screenshotUris = findScreenshots(this.selectedUris);
      const manualTrash = new Set(this.groups.find(group => group.name === TRASH_CATEGORY)?.uris ?? []);
      const names = rules.map(rule => rule.name).concat([REVIEW_CATEGORY, TRASH_CATEGORY]);
      const grouped = new Map<string, string[]>();
      const hints = new Map<string, string>();
      for (const name of names) {
        grouped.set(name, []);
      }
      let unreadable = 0;
      let semanticFailed = false;
      for (let i = 0; i < this.selectedUris.length; i++) {
        const uri = this.selectedUris[i];
        if (manualTrash.has(uri)) {
          grouped.get(TRASH_CATEGORY)?.push(uri);
          hints.set(uri, '已手动加入删除');
          this.progressDone = i + 1;
          continue;
        }
        const screenshot = screenshotUris.has(uri);
        let category = REVIEW_CATEGORY;
        let textLength = 0;
        let hint = '';
        let text = '';
        let wallpaperText = '';
        try {
          const reading = await readPhoto(uri, gifCategory.length > 0);
          if (reading.animatedGif) {
            grouped.get(gifCategory)?.push(uri);
            hints.set(uri, 'GIF 动图');
            this.progressDone = i + 1;
            continue;
          }
          text = reading.text;
          wallpaperText = reading.wallpaperText;
          textLength = text.replace(/\s/g, '').length;
          category = matchCategory(text, rules);
          hint = textLength > 0 ? '已读 ' + textLength + ' 字' : '未检测到文字';
          if (category !== REVIEW_CATEGORY) {
            hint += ' · 按关键词或文字规则归类';
          }
        } catch (error) {
          unreadable++;
          hint = this.errorText(error as BusinessError);
        }
        if (!screenshot && wallpaperText !== text && scene.hasWallpaperCategory()) {
          try {
            const wallpaper = await scene.classify(this.context(), uri, wallpaperText, false);
            if (isWallpaperCategory(wallpaper.category)) {
              category = wallpaper.category;
              hint = wallpaper.hint + ' · 已忽略右下角文字';
            }
          } catch (_error) {
            // Preserve normal text and image classification if wallpaper analysis fails.
          }
        }
        if (category === REVIEW_CATEGORY && !semanticFailed && semantic.shouldAnalyze(textLength)) {
          try {
            category = await semantic.classify(this.context(), text);
            if (category !== REVIEW_CATEGORY) {
              hint += ' · 按文字内容归类';
            } else if (semantic.getReviewHint().length > 0) {
              hint += ' · ' + semantic.getReviewHint();
            }
          } catch (_error) {
            semanticFailed = true;
          }
        }
        if (screenshot && isWallpaperCategory(category)) {
          category = REVIEW_CATEGORY;
          hint = '截图不归入壁纸';
        }
        if (category === REVIEW_CATEGORY && scene.shouldAnalyze(textLength)) {
          try {
            const match = await scene.classify(this.context(), uri, text, screenshot);
            category = match.category;
            if (match.hint.length > 0) {
              hint = match.category === REVIEW_CATEGORY ? hint + ' · ' + match.hint : match.hint;
            }
          } catch (error) {
            hint += ' · 图像识别失败 ' + this.errorText(error as BusinessError);
          }
        }
        hints.set(uri, category === REVIEW_CATEGORY ? hint + ' · 待确认' : hint);
        grouped.get(category)?.push(uri);
        this.progressDone = i + 1;
      }
      this.photoHints = hints;
      this.regroupHistory = [];
      this.resultsVisible = false;
      this.groups = names.map(name => new PhotoGroup(name, grouped.get(name) ?? []));
      this.clearSelection();
      this.refreshRows();
      const reviewCount = grouped.get(REVIEW_CATEGORY)?.length ?? 0;
      this.status = '已完成分组，' + reviewCount + ' 张待确认。 (ﾉ◕ヮ◕)ﾉ'
        + (unreadable > 0 ? '\n有 ' + unreadable + ' 张图片无法读取文字，可在预览中手动分组。 (｡•́ᴗ•̀｡)' : '')
        + (semanticFailed ? '\n文字语义识别暂不可用，本次已使用关键词规则。 (•̀ᴗ•́)و' : '');
      this.classificationFinished = true;
      this.revealResults();
    } catch (error) {
      this.showError('分类设置', error as BusinessError);
    } finally {
      PhotoBackground.finish();
      this.classifying = false;
      this.busy = false;
    }
  }

  private revealResults(): void {
    const request = this.revealRequest;
    setTimeout(() => {
      if (request !== this.revealRequest) {
        return;
      }
      this.getUIContext().animateTo({ duration: 210, curve: Curve.EaseOut }, () => {
        this.resultsVisible = true;
      });
      if (this.rows.totalCount() > 0) {
        this.listScroller.scrollToIndex(1, true, ScrollAlign.START);
      }
    }, 34);
  }

  private changeCategory(uri: string, from: string, to: string): void {
    if (from === to || this.movingUri.length > 0) {
      return;
    }
    const anchor = this.rows.neighbor(uri);
    this.getUIContext().animateTo({ duration: 105, curve: Curve.EaseOut, onFinish: () => {
      this.movePhoto(uri, from, to, anchor);
    } }, () => { this.movingUri = uri; });
  }

  private movePhoto(uri: string, from: string, to: string, anchor: string): void {
    if (this.busy || !this.groups.some(group => group.name === from && group.uris.includes(uri)) ||
      !this.groups.some(group => group.name === to)) {
      this.movingUri = '';
      return;
    }
    this.rememberRegroup(uri);
    this.groups = this.groups.map(group => {
      if (group.name === from) {
        return new PhotoGroup(group.name, group.uris.filter(item => item !== uri));
      }
      if (group.name === to) {
        return new PhotoGroup(group.name, group.uris.concat([uri]));
      }
      return group;
    });
    this.refreshRows();
    this.movingUri = '';
    this.centerPhoto(anchor);
  }

  private rememberRegroup(anchor: string): void {
    this.regroupHistory = this.regroupHistory.concat([new RegroupUndo(this.groups.slice(), new Map<string, string>(this.photoHints), anchor)]);
  }

  private undoRegroup(): void {
    const previous = this.regroupHistory[this.regroupHistory.length - 1];
    if (previous === undefined || this.busy || this.movingUri.length > 0) {
      return;
    }
    this.regroupHistory = this.regroupHistory.slice(0, -1);
    this.groups = previous.groups;
    this.photoHints = previous.hints;
    this.clearSelection();
    this.refreshRows();
    this.centerPhoto(previous.anchor);
    this.showFeedback('已撤销上一次改组。 (｡•ᴗ•｡)');
  }

  private centerPhoto(anchor: string): void {
    const request = ++this.anchorRequest;
    if (anchor.length > 0) {
      setTimeout(() => {
        const index = this.rows.indexOf(anchor);
        if (request === this.anchorRequest && index >= 0) {
          this.listScroller.scrollToIndex(index + 1, true, ScrollAlign.CENTER);
        }
      }, 34);
    }
  }

  private refreshRows(): void {
    const rows: PhotoRow[] = [];
    for (const group of this.groups) {
      if (group.uris.length > 0 || group.name === TRASH_CATEGORY) {
        rows.push(new PhotoRow(group.name, '', group.uris.length));
        group.uris.forEach(uri => rows.push(new PhotoRow(group.name, uri)));
      }
    }
    this.rows.update(rows);
  }

  private clearSelection(): void {
    this.selectionGroup = '';
    this.checkedUris = [];
  }

  private toggleChecked(uri: string, checked: boolean): void {
    if (checked === this.checkedUris.includes(uri)) {
      return;
    }
    this.checkedUris = checked ? this.checkedUris.concat([uri]) : this.checkedUris.filter(item => item !== uri);
  }

  private addCategoryPreset(name: string): void {
    try {
      const next = appendCategoryPreset(this.categoryInput, name);
      if (next === this.categoryInput) {
        this.showFeedback('已有这个类别或同类叫法。 (｡•ᴗ•｡)');
        return;
      }
      this.categoryInput = next;
      this.showFeedback('已添加「' + name + '」。 (๑˃ᴗ˂)ﻭ');
    } catch (error) {
      this.showFeedback((error as Error).message + ' (｡•́ω•̀｡)');
    }
  }

  private reclassifyChecked(target: string): void {
    if (this.busy || this.movingUri.length > 0 || this.selectionGroup !== REVIEW_CATEGORY ||
      target === REVIEW_CATEGORY || target === TRASH_CATEGORY) {
      return;
    }
    const source = this.groups.find(group => group.name === REVIEW_CATEGORY);
    const destination = this.groups.find(group => group.name === target);
    if (source === undefined || destination === undefined) {
      return;
    }
    const checked = new Set(this.checkedUris);
    const moved = source.uris.filter(uri => checked.has(uri));
    if (moved.length === 0) {
      return;
    }
    const remaining = source.uris.filter(uri => !checked.has(uri));
    const merged = Array.from(new Set(destination.uris.concat(moved)));
    this.rememberRegroup(moved[0]);
    this.groups = this.groups.map(group => {
      if (group.name === source.name) {
        return new PhotoGroup(group.name, remaining);
      }
      if (group.name === destination.name) {
        return new PhotoGroup(group.name, merged);
      }
      return group;
    });
    moved.forEach(uri => { this.photoHints.set(uri, '已手动改组'); });
    this.clearSelection();
    this.refreshRows();
    this.centerPhoto(remaining[0] ?? moved[0]);
    this.showFeedback('已将 ' + moved.length + ' 张归入「' + target + '」。 (ﾉ◕ᴗ◕)ﾉ');
  }

  private regroupOptions(): SelectOption[] {
    return this.groups.filter(group => group.name !== REVIEW_CATEGORY && group.name !== TRASH_CATEGORY)
      .map(group => ({ value: group.name } as SelectOption));
  }

  private archiveUris(): string[] {
    const groupName = this.archiveGroup || this.selectionGroup;
    const group = this.groups.find(item => item.name === groupName);
    if (group === undefined || group.name === TRASH_CATEGORY) {
      return [];
    }
    if (this.archiveGroup.length > 0) {
      return group.uris.slice();
    }
    const checked = new Set(this.checkedUris);
    return group.uris.filter(uri => checked.has(uri));
  }

  private openArchivePicker(groupName: string = ''): void {
    if (this.busy) {
      return;
    }
    this.archiveGroup = groupName;
    this.albumSheetVisible = this.archiveUris().length > 0;
  }

  private hasAlbumPermission(permission: Permissions): boolean {
    try {
      return abilityAccessCtrl.createAtManager().verifyAccessTokenSync(
        this.context().applicationInfo.accessTokenId, permission) === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (_error) {
      return false;
    }
  }

  private refreshAlbumPermissionState(): void {
    this.needsAlbumReadPermission = this.needsAlbumReadPermission && !this.hasAlbumPermission(ALBUM_READ_PERMISSION);
    this.needsTrashPermission = this.needsTrashPermission && !this.hasAlbumPermission(TRASH_PERMISSION);
    const pending = this.permissionSettingsPending;
    if (pending !== undefined) {
      this.permissionSettingsPending = undefined;
      const granted = this.hasAlbumPermission(pending);
      this.setAlbumPermissionNeeded(pending, !granted);
      this.status = granted ? '权限已开启，已返回原来的结果页，可以继续操作。 (＾▽＾)' :
        '尚未允许图库访问，可稍后再次授权。 (｡•́‿•̀｡)';
      this.showFeedback(this.status);
      if (granted && pending === ALBUM_READ_PERMISSION && !this.busy) {
        void this.loadExistingAlbums();
      }
    }
  }

  private async requestAlbumPermission(permission: Permissions): Promise<boolean> {
    if (!this.checkAlbumPermissionDeclaration(permission)) {
      return false;
    }
    const manager = abilityAccessCtrl.createAtManager();
    let granted = false;
    try {
      const context = this.context();
      granted = manager.verifyAccessTokenSync(context.applicationInfo.accessTokenId, permission) ===
        abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
      if (!granted) {
        const result = await manager.requestPermissionsFromUser(context, [permission]);
        granted = result.authResults[0] === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
      }
    } catch (error) {
      granted = this.hasAlbumPermission(permission);
      if (granted) {
        this.setAlbumPermissionNeeded(permission, false);
        return true;
      }
      this.status = '系统未能发起图库授权。' + this.errorText(error as BusinessError) + ' (•́_•̀)';
      this.setAlbumPermissionNeeded(permission, true);
      this.showFeedback(this.status);
      return false;
    }
    this.setAlbumPermissionNeeded(permission, !granted);
    if (!granted) {
      this.status = '未获图库' + (permission === ALBUM_READ_PERMISSION ? '读取' : '写入') +
        '权限，请点「去系统授权」。 (｡•́ω•̀｡)';
      this.showFeedback(this.status);
    }
    return granted;
  }

  private setAlbumPermissionNeeded(permission: Permissions, needed: boolean): void {
    if (permission === ALBUM_READ_PERMISSION) {
      this.needsAlbumReadPermission = needed;
    } else {
      this.needsTrashPermission = needed;
    }
  }

  private checkAlbumPermissionDeclaration(permission: Permissions): boolean {
    try {
      const ownBundle = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_REQUESTED_PERMISSION);
      if (ownBundle.reqPermissionDetails.some(detail => detail.name === permission)) {
        return true;
      }
    } catch (_error) {
      // If metadata is unavailable, let the system handle the permission request.
      return true;
    }
    this.setAlbumPermissionNeeded(permission, false);
    if (permission === ALBUM_READ_PERMISSION) {
      this.albumReadUnavailable = true;
    } else {
      this.albumWriteUnavailable = true;
    }
    return false;
  }

  private async openAlbumPermissionSettings(permission: Permissions): Promise<void> {
    if (this.busy || !this.checkAlbumPermissionDeclaration(permission)) {
      return;
    }
    this.busy = true;
    let granted = false;
    const alreadyGranted = this.hasAlbumPermission(permission);
    const purpose = permission === ALBUM_READ_PERMISSION ? '读取相册' : '保存和移动照片';
    try {
      granted = alreadyGranted;
      if (!granted) {
        this.status = '请在系统授权面板中允许' + purpose + '，完成后会回到这里。 (｡･ω･｡)';
        const context = this.context();
        const manager = abilityAccessCtrl.createAtManager();
        const first = await manager.requestPermissionsFromUser(context, [permission]);
        granted = this.hasAlbumPermission(permission);
        if (!granted && first.dialogShownResults?.[0] === false) {
          await manager.requestPermissionOnSetting(context, [permission]);
          granted = this.hasAlbumPermission(permission);
        }
      }
      this.setAlbumPermissionNeeded(permission, !granted);
      this.status = granted ? (alreadyGranted ? '已允许' : '授权完成，已返回应用，可继续') + purpose + '。 (•ᴗ•)' :
        '尚未允许' + purpose + '，你可以稍后再次授权。 (´･ᴗ･`)';
    } catch (_error) {
      try {
        const context = this.context();
        this.permissionSettingsPending = permission;
        await context.startAbility({
          bundleName: 'com.huawei.hmos.settings',
          abilityName: 'com.huawei.hmos.settings.MainAbility',
          uri: 'application_info_entry',
          parameters: { pushParams: context.abilityInfo.bundleName }
        });
        this.status = '已打开系统应用设置，请在权限中允许图片和视频；返回后会自动刷新授权状态。 (｡･∀･)ﾉ';
      } catch (_settingsError) {
        this.permissionSettingsPending = undefined;
        this.status = '请在「设置 › 应用和元服务 › 分图匣 › 权限」中检查图片和视频权限。 (•̀ω•́)';
      }
    } finally {
      this.busy = false;
    }
    if (granted && permission === ALBUM_READ_PERMISSION) {
      await this.loadExistingAlbums();
      this.showFeedback('已允许读取相册，列表已刷新。 (◕‿◕)');
    } else {
      this.showFeedback(this.status);
    }
  }

  private async loadExistingAlbums(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      if (!await this.requestAlbumPermission(ALBUM_READ_PERMISSION)) {
        return;
      }
      this.albums = await this.existingAlbums.list(photoAccessHelper.getPhotoAccessHelper(this.context()));
      this.albumNames = this.albums.map(album => album.albumName);
      this.noWritableAlbums = this.albums.length === 0;
      this.status = this.noWritableAlbums ?
        '系统未返回可供应用写入的相册。可在图库新建普通相册，返回后刷新。 (´･ω･`)' :
        '请为要归档的分类选择目标相册。 (｡•ᴗ•｡)';
      if (this.noWritableAlbums) {
        this.showFeedback(this.status);
      }
    } catch (error) {
      this.needsAlbumReadPermission = !this.hasAlbumPermission(ALBUM_READ_PERMISSION);
      this.showError('读取已有相册', error as BusinessError);
      this.showFeedback(this.status);
    } finally {
      this.busy = false;
    }
  }

  private albumIndex(group: string): number {
    return this.albums.findIndex(album => album.albumUri === this.albumTargets.get(group));
  }

  private selectedAlbumName(group: string): string {
    return this.albumNames[this.albumIndex(group)] ?? '选择目标相册';
  }

  private setAlbumTarget(group: string, index: number): void {
    const album = this.albums[index];
    if (album !== undefined) {
      const targets = new Map<string, string>(this.albumTargets);
      targets.set(group, album.albumUri);
      this.albumTargets = targets;
    }
  }

  private mappedCount(): number {
    return this.groups.filter(group => group.name !== TRASH_CATEGORY && this.albumIndex(group.name) >= 0)
      .reduce((count, group) => count + group.uris.length, 0);
  }

  private async showMoveDeleteNotice(count: number): Promise<void> {
    this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
      this.moveDeleteNoticeCount = count;
    });
    // Let the explanation render before opening the system confirmation; no extra user action.
    await new Promise<void>((resolve) => { setTimeout(resolve, 180); });
  }

  private async archiveToExisting(allGroups: boolean): Promise<void> {
    if (this.busy) {
      return;
    }
    const groupName = this.archiveGroup || this.selectionGroup;
    const selected = allGroups ? [] : this.archiveUris();
    const groups = this.groups.filter(group => group.name !== TRASH_CATEGORY && group.uris.length > 0 &&
      (allGroups || group.name === groupName) && this.albumIndex(group.name) >= 0);
    if (groups.length === 0 || (!allGroups && selected.length === 0)) {
      return;
    }
    this.busy = true;
    try {
      if (!await this.requestAlbumPermission(ALBUM_READ_PERMISSION) ||
        !await this.requestAlbumPermission(TRASH_PERMISSION)) {
        return;
      }
      this.albumSheetVisible = false;
      const context = this.context();
      const helper = photoAccessHelper.getPhotoAccessHelper(context);
      this.archiveTotal = groups.reduce((sum, group) => sum + (allGroups ? group.uris.length : selected.length), 0);
      this.archiveDone = 0;
      this.archiving = true;
      this.archiveStage = '正在准备归档';
      const batchUris = this.selectedUris.slice();
      const completed = new Set<string>();
      const cleanup = new Map<string, string>();
      const cleanupAlbums = new Map<string, photoAccessHelper.Album>();
      let alreadyInTarget = 0;
      let issue = '';
      let total = 0;
      for (const group of groups) {
        const uris = allGroups ? group.uris : selected;
        const preparedBefore = total;
        total += uris.length;
        this.archiveStage = '正在复制并校验 · ' + group.name;
        const album = this.albums[this.albumIndex(group.name)];
        const result = await this.existingAlbums.prepareMove(helper, album,
          uris, batchUris, context, (count: number) => { this.archiveDone = preparedBefore + count; });
        result.confirmed.forEach(uri => { completed.add(uri); });
        alreadyInTarget += result.confirmed.size;
        result.copiedAndVerified.forEach((assetUri, uri) => {
          cleanup.set(uri, assetUri);
          cleanupAlbums.set(uri, album);
        });
        if (result.issue.length > 0) {
          issue = result.issue;
        }
      }
      this.archiveStage = '正在复核目标副本';
      const verified = Array.from(cleanup.keys());
      for (let offset = 0; offset < verified.length; offset += 300) {
        const pendingOriginals = verified.slice(offset, offset + 300);
        const originals: string[] = [];
        const assetUris: string[] = [];
        const targets = new Set(pendingOriginals.map(uri => cleanupAlbums.get(uri)));
        for (const album of targets) {
          if (album === undefined) {
            continue;
          }
          const candidates = pendingOriginals.filter(uri => cleanupAlbums.get(uri) === album);
          const result = await this.existingAlbums.verifyPreparedMove(helper, album, candidates, batchUris, context);
          result.confirmed.forEach(uri => { completed.add(uri); });
          alreadyInTarget += result.confirmed.size;
          result.copiedAndVerified.forEach((assetUri, uri) => {
            originals.push(uri);
            assetUris.push(assetUri);
          });
          if (result.issue.length > 0) {
            issue = result.issue;
          }
        }
        if (assetUris.length === 0) {
          continue;
        }
        try {
          this.archiveStage = '等待系统确认完成移动';
          await this.showMoveDeleteNotice(assetUris.length);
          await photoAccessHelper.MediaAssetChangeRequest.deleteAssets(context, assetUris);
          originals.forEach(uri => { completed.add(uri); });
        } catch (error) {
          const failure = error as BusinessError;
          this.needsTrashPermission = !this.hasAlbumPermission(TRASH_PERMISSION);
          issue = '部分副本已就绪，原图尚未移入「最近删除」，可再次移动。' + this.errorText(failure);
          break;
        } finally {
          this.moveDeleteNoticeCount = 0;
        }
      }
      this.removeFromBatch(completed);
      const moved = completed.size - alreadyInTarget;
      const pending = total - completed.size;
      const summary = '已移动 ' + moved + ' 张' + (alreadyInTarget > 0 ? '，已在目标相册 ' + alreadyInTarget + ' 张' : '') +
        (pending > 0 ? '，' + pending + ' 张未完成' : '') + '。';
      const notice = summary + (pending > 0 ? ' (•́ᴗ•̀)' : ' (๑˃ᴗ˂)ﻭ');
      this.status = notice + (issue.length > 0 ? '\n' + issue + ' (｡•́-•̀｡)' : '');
      this.showFeedback(notice);
      if (moved > 0) {
        this.archivedBannerCount = moved;
      }
    } catch (error) {
      this.showError('移动到已有相册', error as BusinessError);
      this.showFeedback(this.status);
    } finally {
      this.moveDeleteNoticeCount = 0;
      this.archiving = false;
      this.busy = false;
    }
  }

  private removeFromBatch(uris: Set<string>): void {
    if (uris.size === 0) {
      return;
    }
    this.regroupHistory = [];
    this.selectedUris = this.selectedUris.filter(uri => !uris.has(uri));
    this.groups = this.groups.map(group => new PhotoGroup(group.name, group.uris.filter(uri => !uris.has(uri))));
    this.checkedUris = this.checkedUris.filter(uri => !uris.has(uri));
    if (this.checkedUris.length === 0) {
      this.clearSelection();
    }
    this.refreshRows();
  }

  private confirmTrash(): void {
    const uris = this.groups.find(group => group.name === TRASH_CATEGORY)?.uris.slice() ?? [];
    this.confirmTrashUris(uris);
  }

  private confirmTrashUris(uris: string[]): void {
    if (uris.length === 0 || this.busy) {
      return;
    }
    this.albumSheetVisible = false;
    this.getUIContext().showAlertDialog({
      title: '移到最近删除？',
      message: '将选中的 ' + uris.length + ' 张原照片移到系统图库的「最近删除」。 (｡･_･｡)',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '移到最近删除', fontColor: $r('app.color.danger_text'),
        action: () => { void this.trashPhotos(uris); } }
    });
  }

  private trashCount(): number {
    return this.groups.find(group => group.name === TRASH_CATEGORY)?.uris.length ?? 0;
  }

  private async trashPhotos(uris: string[]): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    const moved = new Set<string>();
    try {
      if (!await this.requestAlbumPermission(TRASH_PERMISSION)) {
        return;
      }
      for (let offset = 0; offset < uris.length; offset += 300) {
        const batch = uris.slice(offset, offset + 300);
        await photoAccessHelper.MediaAssetChangeRequest.deleteAssets(this.context(), batch);
        batch.forEach(uri => moved.add(uri));
      }
      this.status = '已将 ' + moved.size + ' 张原照片移到「最近删除」。 (｡•ᵕ•｡)';
    } catch (error) {
      this.needsTrashPermission = !this.hasAlbumPermission(TRASH_PERMISSION);
      this.status = '已移到最近删除 ' + moved.size + ' 张，其余照片仍保留。' +
        this.errorText(error as BusinessError) + ' (｡•́_•̀｡)';
    } finally {
      if (moved.size > 0) {
        moved.forEach(uri => this.photoHints.delete(uri));
        this.removeFromBatch(moved);
      }
      this.busy = false;
      this.getUIContext().getPromptAction().showToast({ message: this.status });
    }
  }


  private showFeedback(message: string): void {
    if (this.feedbackTimer >= 0) {
      clearTimeout(this.feedbackTimer);
    }
    this.getUIContext().animateTo({ duration: 150, curve: Curve.EaseOut }, () => { this.feedback = message; });
    this.feedbackTimer = setTimeout(() => {
      this.getUIContext().animateTo({ duration: 130, curve: Curve.EaseIn }, () => { this.feedback = ''; });
      this.feedbackTimer = -1;
    }, 3500);
  }

  private errorText(error: BusinessError): string {
    return (error.code ? '错误码 ' + error.code + '。' : '') + error.message;
  }

  private showError(step: string, error: BusinessError): void {
    this.status = step + '失败。' + this.errorText(error) + ' (╯•﹏•╰)';
  }


  private currentStep(): number {
    if (this.selectedUris.length === 0) {
      return 1;
    }
    return this.groups.length === 0 ? 2 : 3;
  }

  private groupDot(name: string): ResourceColor {
    if (name === REVIEW_CATEGORY) {
      return $r('app.color.review_text');
    }
    if (name === TRASH_CATEGORY) {
      return $r('app.color.danger_text');
    }
    const index = this.groups.findIndex(group => group.name === name);
    return GROUP_DOTS[Math.max(0, index) % GROUP_DOTS.length];
  }

  private categoryCount(): number {
    return this.categoryInput.split('\n').filter(line => line.trim().length > 0).length;
  }

  private progressPercent(): number {
    const total = this.selectedUris.length;
    return total > 0 ? Math.round(this.progressDone * 100 / total) : 0;
  }

  private openPhotoPreview(uri: string): void {
    if (this.previewTotal > 0) {
      return;
    }
    const photos = this.rows.photos();
    const index = photos.findIndex(row => row.uri === uri);
    if (index < 0) {
      return;
    }
    this.previewRows.update(photos);
    this.previewStart = index;
    this.previewPosition = index;
    this.previewTotal = photos.length;
    this.previewVisible = true;
  }

  @Builder
  photoPreview() {
    Column() {
      Row() {
        Text((this.previewPosition + 1) + ' / ' + this.previewTotal)
          .fontSize(14).fontColor('#EEEEEE').accessibilityDescription('当前照片和总张数')
          .padding({ left: 12, right: 12, top: 6, bottom: 6 }).borderRadius(16).backgroundColor('#2BFFFFFF')
        Blank()
        Button('关闭')
          .height(44).padding({ left: 20, right: 20 }).borderRadius(22)
          .backgroundColor('#33FFFFFF').fontColor(Color.White)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
          .onClick(() => { this.previewVisible = false; })
      }
      .justifyContent(FlexAlign.End).width('100%')
      .padding({ left: 16, right: 16, top: 10, bottom: 10 })

      Swiper() {
        LazyForEach(this.previewRows, (row: PhotoRow) => {
          PhotoPreviewSlide({ uri: row.uri })
        }, (row: PhotoRow) => row.uri)
      }
      .width('100%').layoutWeight(1)
      .index(this.previewStart).loop(false).indicator(false).cachedCount(1).duration(220)
      .onChange(index => { this.previewPosition = index; })
    }
    .width('100%').height('100%').backgroundColor('#101010')
  }

  @Builder
  groupHeader(row: PhotoRow) {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Row().width(10).height(10).borderRadius(5).backgroundColor(this.groupDot(row.group))
          .accessibilityLevel('no')
        Text(row.group).fontSize(18).fontWeight(FontWeight.Bold).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
          .fontColor(row.group === TRASH_CATEGORY ? $r('app.color.danger_text') : $r('app.color.main_text'))
        Text(row.count + ' 张').fontSize(13).flexShrink(0)
          .fontColor(row.group === REVIEW_CATEGORY && row.count > 0 ? $r('app.color.review_text') :
            $r('app.color.secondary_text'))
          .padding({ left: 9, right: 9, top: 4, bottom: 4 }).borderRadius(12)
          .backgroundColor(row.group === REVIEW_CATEGORY && row.count > 0 ? $r('app.color.review_surface') :
            $r('app.color.summary'))
        Blank()
        if (row.group !== TRASH_CATEGORY) {
          Button(this.selectionGroup === row.group ? '结束多选' : '多选').fontSize(13).flexShrink(0)
            .height(36).padding({ left: 14, right: 14 }).borderRadius(18)
            .enabled(!this.busy && this.movingUri.length === 0)
            .backgroundColor(this.selectionGroup === row.group ? $r('app.color.accent') : $r('app.color.panel'))
            .fontColor(this.selectionGroup === row.group ? $r('app.color.on_accent') : $r('app.color.main_text'))
            .border({ width: 1, color: this.selectionGroup === row.group ? $r('app.color.accent') : $r('app.color.outline') })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
            .responseRegion({ x: 0, y: -4, width: '100%', height: 44 })
            .onClick(() => {
              const next = this.selectionGroup === row.group ? '' : row.group;
              this.getUIContext().animateTo({ duration: 140, curve: Curve.EaseOut }, () => {
                this.clearSelection();
                this.selectionGroup = next;
              });
            })
        }
      }
      .width('100%')
      if (row.group === TRASH_CATEGORY) {
        Text('手动归入后确认删除，原照片会进入系统「最近删除」。 ( •̀ ᴗ •́ )')
          .fontSize(13).fontColor($r('app.color.secondary_text'))
        if (row.count > 0) {
          Button('打开系统图库').fontSize(13).height(40).borderRadius(20).enabled(!this.busy)
            .backgroundColor($r('app.color.summary')).fontColor($r('app.color.main_text'))
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
            .onClick(() => { void this.openGallery('请在系统图库中核对并删除对应原照片。 (｡･ᴗ･｡)'); })
        }
      } else if (row.group === REVIEW_CATEGORY && this.selectionGroup.length === 0 && row.count > 1) {
        Text('点「多选」可一次给多张换组。 (•ᴗ•)').fontSize(13).fontColor($r('app.color.review_text'))
      }
      if (row.group !== TRASH_CATEGORY && this.selectionGroup.length === 0 && row.count > 0) {
        Row({ space: 8 }) {
          if (this.albumNames.length > 0) {
            Select(this.albumNames.map(name => ({ value: name } as SelectOption)))
              .selected(this.albumIndex(row.group)).value(this.selectedAlbumName(row.group)).layoutWeight(1)
              .enabled(!this.busy).onSelect(index => { this.setAlbumTarget(row.group, index); })
          }
          Button('整组归档').fontSize(13).height(40).padding({ left: 16, right: 16 }).borderRadius(20)
            .enabled(!this.busy && this.movingUri.length === 0)
            .backgroundColor($r('app.color.summary')).fontColor($r('app.color.main_text'))
            .border({ width: 1, color: $r('app.color.outline') })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
            .onClick(() => { this.openArchivePicker(row.group); })
        }
        .width('100%')
      }
    }
    .padding({ top: 18, bottom: 6, left: 4, right: 4 }).width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  thumbnail(row: PhotoRow) {
    Image(row.uri).width(66).height(66).objectFit(ImageFit.Cover).borderRadius(14)
      .draggable(false).accessibilityLevel('no')
  }

  @Builder
  photoHint(row: PhotoRow) {
    Text(row.group === TRASH_CATEGORY ? photoDisplayName(row.uri) : this.photoHints.get(row.uri) ?? '')
      .fontSize(13).fontColor($r('app.color.secondary_text')).width('100%')
  }

  @Builder
  photoRow(row: PhotoRow) {
    if (this.selectionGroup === row.group) {
      Row({ space: 12 }) {
        Checkbox({ name: row.uri }).select(this.checkedUris.includes(row.uri))
          .selectedColor($r('app.color.accent')).accessibilityLevel('no').focusable(false)
          .hitTestBehavior(HitTestMode.None)
        this.thumbnail(row)
        Column({ space: 5 }) {
          Text(this.checkedUris.includes(row.uri) ? '已选中' : row.group)
            .fontSize(15).fontWeight(FontWeight.Medium).fontColor($r('app.color.main_text')).width('100%')
          this.photoHint(row)
        }
        .layoutWeight(1)
      }
      .width('100%').constraintSize({ minHeight: 88 }).padding(10).borderRadius(18)
      .backgroundColor(this.checkedUris.includes(row.uri) ? $r('app.color.summary') : $r('app.color.panel'))
      .border({ width: 1, color: this.checkedUris.includes(row.uri) ? $r('app.color.accent') : $r('app.color.outline') })
      .focusable(true).accessibilityGroup(true).accessibilityText('选择照片')
      .accessibilityChecked(this.checkedUris.includes(row.uri))
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => {
        if (!this.busy) {
          this.getUIContext().animateTo({ duration: 115, curve: Curve.EaseOut }, () => {
            this.toggleChecked(row.uri, !this.checkedUris.includes(row.uri));
          });
        }
      })
    } else {
      Row({ space: 12 }) {
        Button({ type: ButtonType.Normal, stateEffect: true }) {
          this.thumbnail(row)
        }
        .width(66).height(66).padding(0).borderRadius(14).backgroundColor(Color.Transparent)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.92 })
        .accessibilityText('查看大图').onClick(() => { this.openPhotoPreview(row.uri); })
        Column({ space: 5 }) {
          Select(this.groups.map(group => ({ value: group.name } as SelectOption)))
            .value(row.group).width('100%').enabled(!this.busy && this.selectionGroup.length === 0)
            .fontColor($r('app.color.main_text')).backgroundColor($r('app.color.field'))
            .border({ width: 1, color: $r('app.color.outline') })
            .onSelect(index => { this.changeCategory(row.uri, row.group, this.groups[index].name); })
          this.photoHint(row)
        }
        .layoutWeight(1)
      }
      .width('100%').constraintSize({ minHeight: 88 }).padding(10).borderRadius(18)
      .backgroundColor($r('app.color.panel')).border({ width: 1, color: $r('app.color.outline') })
      .opacity(this.movingUri === row.uri ? 0 : 1)
      .translate({ x: this.movingUri === row.uri ? 16 : 0 })
      .scale({ x: this.movingUri === row.uri ? 0.97 : 1, y: this.movingUri === row.uri ? 0.97 : 1 })
    }
  }

  @Builder
  stepPill(index: number) {
    Row({ space: 6 }) {
      Text(this.currentStep() > index ? '✓' : String(index))
        .fontSize(12).fontWeight(FontWeight.Bold).width(20).height(20).borderRadius(10)
        .textAlign(TextAlign.Center)
        .fontColor(this.currentStep() >= index ? $r('app.color.on_accent') : $r('app.color.secondary_text'))
        .backgroundColor(this.currentStep() >= index ? $r('app.color.accent') : $r('app.color.step_idle'))
      Text(STEP_LABELS[index - 1]).fontSize(13).maxLines(1)
        .fontWeight(this.currentStep() === index ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.currentStep() >= index ? $r('app.color.main_text') : $r('app.color.secondary_text'))
    }
    .padding({ left: 7, right: 11, top: 6, bottom: 6 }).borderRadius(16)
    .backgroundColor(this.currentStep() === index ? $r('app.color.panel') : Color.Transparent)
    .animation({ duration: 220, curve: Curve.FastOutSlowIn })
    .accessibilityGroup(true)
    .accessibilityText('第' + index + '步，' + STEP_LABELS[index - 1] + (this.currentStep() === index ? '，当前步骤' : ''))
  }

  @Builder
  stepGuide() {
    Row() {
      this.stepPill(1)
      Text('›').fontSize(16).fontColor($r('app.color.secondary_text')).accessibilityLevel('no')
      this.stepPill(2)
      Text('›').fontSize(16).fontColor($r('app.color.secondary_text')).accessibilityLevel('no')
      this.stepPill(3)
    }
    .width('100%').justifyContent(FlexAlign.SpaceBetween)
  }

  @Builder
  controls() {
      Column({ space: 12 }) {
        Column({ space: 14 }) {
          Row({ space: 14 }) {
            Column({ space: 6 }) {
              Text($r('app.string.EntryAbility_label')).fontSize(28).fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.main_text'))
              Text('让图片归类，不再成为一种负担 (๑˃̵ᴗ˂̵)و')
                .fontSize(14).fontColor($r('app.color.secondary_text'))
            }
            .alignItems(HorizontalAlign.Start).layoutWeight(1)
            Image($r('app.media.photosort_icon'))
              .width(this.groups.length === 0 ? 72 : 56).aspectRatio(1).borderRadius(20).draggable(false)
              .border({ width: 2, color: $r('app.color.panel') })
              .shadow({ radius: 16, color: $r('app.color.icon_glow'), offsetY: 4 })
              .animation({ duration: 240, curve: Curve.FastOutSlowIn })
              .accessibilityLevel('no')
          }
          .width('100%')
          this.stepGuide()
        }
        .width('100%').padding({ left: 18, right: 18, top: 18, bottom: 12 }).borderRadius(24)
        .linearGradient({ angle: 135, colors: [[$r('app.color.hero_start'), 0], [$r('app.color.hero_end'), 1]] })
        .border({ width: 1, color: $r('app.color.outline') })
        .opacity(this.heroShown ? 1 : 0).translate({ y: this.heroShown ? 0 : 10 })
        .onAppear(() => {
          if (!this.heroShown) {
            this.getUIContext().animateTo({ duration: 320, curve: Curve.FastOutSlowIn }, () => {
              this.heroShown = true;
            });
          }
        })
        Row({ space: 12 }) {
          Row().width(4).borderRadius(2).backgroundColor($r('app.color.accent')).alignSelf(ItemAlign.Stretch)
            .constraintSize({ minHeight: 22 }).accessibilityLevel('no')
          Column({ space: 8 }) {
            Row({ space: 8 }) {
              Text(this.classifying ? '正在离线分类 · ' + this.progressDone + ' / ' + this.selectedUris.length +
                ' (ง •̀_•́)ง' : this.status)
                .fontSize(15).fontColor($r('app.color.main_text')).layoutWeight(1)
              if (this.classifying) {
                Text(this.progressPercent() + '%').fontSize(14).fontWeight(FontWeight.Bold)
                  .fontColor($r('app.color.accent'))
              }
            }
            .width('100%').alignItems(VerticalAlign.Top)
            if (this.classifying || this.classificationFinished) {
              ClassificationRunner({ done: this.progressDone, total: Math.max(1, this.progressDone, this.selectedUris.length), finished: this.classificationFinished })
              Text('你可以去做自己的事，软件会在后台自动运行！ (๑•̀ᴗ-)✧\n若系统暂停后台运行，返回后会继续。')
                .fontSize(13).fontColor($r('app.color.secondary_text')).width('100%')
            }
          }
          .layoutWeight(1)
        }
        .width('100%').padding({ left: 12, right: 15, top: 14, bottom: 14 })
        .backgroundColor($r('app.color.panel')).borderRadius(18)
        .border({ width: 1, color: $r('app.color.outline') })
        .alignItems(VerticalAlign.Top)
        if (this.smokeStatus.length > 0) {
          Text(this.smokeStatus).fontSize(14).fontColor($r('app.color.secondary_text'))
        }
        if (this.selectedUris.length > 0) {
          Button(this.groups.length === 0 ? '开始离线分类' : '重新分类').enabled(!this.busy)
            .width('100%').height(50).borderRadius(25).fontSize(16).fontWeight(FontWeight.Medium)
            .backgroundColor($r('app.color.accent')).fontColor($r('app.color.on_accent'))
            .shadow({ radius: 14, color: $r('app.color.accent_shadow'), offsetY: 5 })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
            .onClick(() => { this.classify(); })
        }
        Button(this.selectedUris.length === 0 ? '从系统图库选图' : '重新选图')
          .enabled(!this.busy).width('100%').height(50).borderRadius(25)
          .fontSize(16).fontWeight(FontWeight.Medium)
          .backgroundColor(this.selectedUris.length === 0 ? $r('app.color.accent') : $r('app.color.panel'))
          .fontColor(this.selectedUris.length === 0 ? $r('app.color.on_accent') : $r('app.color.main_text'))
          .border({ width: this.selectedUris.length === 0 ? 0 : 1, color: $r('app.color.outline') })
          .shadow({ radius: this.selectedUris.length === 0 ? 14 : 0, color: $r('app.color.accent_shadow'),
            offsetY: this.selectedUris.length === 0 ? 5 : 0 })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
          .onClick(() => { this.choosePhotos(); })
        Button('隐私说明', { type: ButtonType.Normal }).height(40).backgroundColor(Color.Transparent)
          .fontSize(14).fontColor($r('app.color.secondary_text')).borderRadius(20)
          .onClick(() => {
            this.getUIContext().showAlertDialog({
              title: '隐私说明',
              message: '应用对你通过系统选图器选中的照片进行离线分类，照片和识别文字不会上传。读取已有相册需要图库读权限，归档到指定相册和删除原图需要图库写权限。当前分类结果保存在内存中，应用退出后清除。',
              confirm: { value: '关闭', action: () => {} }
            });
          })
        if (this.selectedUris.length > 0) {
          Column({ space: 10 }) {
            if (this.groups.length === 0 && this.selectedUris.length < BATCH_LIMIT) {
              Button('追加照片 · 已选 ' + this.selectedUris.length + ' / ' + BATCH_LIMIT)
                .enabled(!this.busy).width('100%').height(44).borderRadius(22)
                .backgroundColor($r('app.color.summary')).fontColor($r('app.color.main_text'))
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
                .onClick(() => { this.choosePhotos(true); })
            }
            Row({ space: 8 }) {
              Text('分类设置').fontSize(18).fontWeight(FontWeight.Bold).fontColor($r('app.color.main_text'))
              Text(this.categoryCount() + ' 类').fontSize(12).fontColor($r('app.color.secondary_text'))
                .padding({ left: 8, right: 8, top: 3, bottom: 3 }).borderRadius(10)
                .backgroundColor($r('app.color.summary'))
            }
            TextArea({ text: this.categoryInput, placeholder: '每行一个类别' })
              .constraintSize({ minHeight: 128 }).enabled(!this.busy).maxLength(600)
              .fontColor($r('app.color.main_text')).backgroundColor($r('app.color.field'))
              .border({ width: 1, color: $r('app.color.outline') }).borderRadius(16)
              .onChange(value => { this.categoryInput = value; })
            Text('每行一类。可加说明，如「知识：数学题」。 (๑•ᴗ•๑)')
              .fontSize(13).fontColor($r('app.color.secondary_text'))
            this.categoryPresets('支持画面识别', IMAGE_PRESETS)
            this.categoryPresets('按图片中的文字判断', TEXT_PRESETS)
            Text('自定义类别可写成「饭饭：美食」。带具体条件的说明主要参考图片里的文字。 (｡◕‿◕｡)')
              .fontSize(13).fontColor($r('app.color.secondary_text'))
            Button(this.groups.length === 0 ? '开始离线分类' : '重新分类').enabled(!this.busy)
              .width('100%').height(50).borderRadius(25).fontSize(16).fontWeight(FontWeight.Medium)
              .backgroundColor($r('app.color.accent')).fontColor($r('app.color.on_accent'))
              .shadow({ radius: 14, color: $r('app.color.accent_shadow'), offsetY: 5 })
              .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
              .onClick(() => { this.classify(); })
          }
          .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: 10 })))
          .padding(16).width('100%').alignItems(HorizontalAlign.Start)
          .borderRadius(22).backgroundColor($r('app.color.panel'))
          .border({ width: 1, color: $r('app.color.outline') })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .padding({ top: 16, bottom: 6 }).width('100%')
  }

  @Builder
  categoryPresets(title: string, names: string[]) {
    Column({ space: 6 }) {
      Text(title).fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('app.color.secondary_text'))
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(names, (name: string) => {
          Button('+ ' + name).fontSize(13).constraintSize({ minHeight: 40 })
            .padding({ left: 12, right: 14 }).margin({ right: 6, bottom: 6 }).borderRadius(20)
            .backgroundColor($r('app.color.field')).fontColor($r('app.color.main_text'))
            .border({ width: 1, color: $r('app.color.outline') })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.93 })
            .accessibilityText('添加分类' + name).enabled(!this.busy)
            .onClick(() => { this.addCategoryPreset(name); })
        }, (name: string) => name)
      }.width('100%')
    }.alignItems(HorizontalAlign.Start).width('100%')
  }

  @Builder
  feedbackLink(label: string, accessibilityLabel: string, open: () => void) {
    Row() {
      Text(label).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.feedback_link'))
        .textAlign(TextAlign.Center).decoration({ type: TextDecorationType.Underline, color: $r('app.color.feedback_border') })
        .enabled(!this.busy).focusable(true).accessibilityRole(AccessibilityRoleType.HYPERLINK)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
        .accessibilityText(accessibilityLabel).onClick(open)
    }
    .justifyContent(FlexAlign.Center).width('100%').constraintSize({ minHeight: 60 })
    .padding({ left: 18, right: 18, top: 16, bottom: 16 }).borderRadius(20)
    .linearGradient({ angle: 120, colors: [[$r('app.color.feedback_card_start'), 0], [$r('app.color.feedback_card_end'), 1]] })
    .border({ width: 1.5, color: $r('app.color.feedback_border') })
    .shadow({ radius: 12, color: $r('app.color.bar_shadow'), offsetY: 4 })
  }

  @Builder
  archivePicker() {
    Column({ space: 14 }) {
      Row({ space: 12 }) {
        Image($r('app.media.photosort_icon')).width(50).height(50).borderRadius(14).draggable(false)
          .accessibilityLevel('no')
        Column({ space: 4 }) {
          Text(this.archiveGroup.length > 0 ? '整组归档' : '归档已选').fontSize(20).fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.main_text')).width('100%')
          Text((this.archiveGroup.length > 0 ? this.archiveGroup : this.selectionGroup) + ' · ' +
            this.archiveUris().length + ' 张照片').fontSize(14).fontColor($r('app.color.secondary_text')).width('100%')
        }
        .layoutWeight(1)
      }
      .width('100%').padding(14).borderRadius(20)
      .linearGradient({ angle: 135, colors: [[$r('app.color.hero_start'), 0], [$r('app.color.hero_end'), 1]] })
      if (this.albumNames.length > 0) {
        Select(this.albumNames.map(name => ({ value: name } as SelectOption)))
          .selected(this.albumIndex(this.archiveGroup || this.selectionGroup))
          .value(this.selectedAlbumName(this.archiveGroup || this.selectionGroup)).width('100%').enabled(!this.busy)
          .onSelect(index => { this.setAlbumTarget(this.archiveGroup || this.selectionGroup, index); })
        Button('移动到目标相册').width('100%').height(50).borderRadius(25).fontSize(16).fontWeight(FontWeight.Medium)
          .enabled(!this.busy && this.albumIndex(this.archiveGroup || this.selectionGroup) >= 0)
          .backgroundColor($r('app.color.accent')).fontColor($r('app.color.on_accent'))
          .shadow({ radius: 14, color: $r('app.color.accent_shadow'), offsetY: 5 })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
          .onClick(() => { void this.archiveToExisting(false); })
      } else {
        Button(this.needsAlbumReadPermission ? '重试读取相册' : '读取已有相册')
          .width('100%').height(44).borderRadius(22).enabled(!this.busy)
          .backgroundColor($r('app.color.summary')).fontColor($r('app.color.main_text'))
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
          .onClick(() => { void this.loadExistingAlbums(); })
        this.albumReadPermissionHelp()
      }
      if (this.noWritableAlbums) {
        Text('可在图库创建普通相册，返回后重新读取。 (｡･ᴗ･)ノ')
          .fontSize(14).fontColor($r('app.color.secondary_text')).width('100%')
      }
      Text('移动会先校验目标副本，再将原图放入「最近删除」。系统的“删除”确认是完成移动的最后一步。 ( •̀ω•́ )')
        .fontSize(13).fontColor($r('app.color.secondary_text')).width('100%')
        .padding(12).borderRadius(14).backgroundColor($r('app.color.field'))
      if (this.archiveGroup.length === 0 && this.checkedUris.length > 0) {
        Button('删除已选 · ' + this.checkedUris.length)
          .width('100%').height(44).borderRadius(22).enabled(!this.busy)
          .backgroundColor($r('app.color.danger_surface')).fontColor($r('app.color.danger_text'))
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
          .onClick(() => { this.confirmTrashUris(this.archiveUris()); })
      }
      this.albumPermissionActions()
    }
    .width('100%').padding({ top: 14, bottom: 18, left: 20, right: 20 })
  }

  @Builder
  albumReadPermissionHelp() {
    if (this.albumReadUnavailable) {
      Text('此安装包缺少读取相册所需的权限。可用系统选图器继续分类。 (｡･ᴗ･｡)')
        .fontSize(13).fontColor($r('app.color.secondary_text')).width('100%')
    }
  }

  @Builder
  albumPermissionActions() {
    if (this.needsAlbumReadPermission) {
      Button('允许读取相册').width('100%').height(44).borderRadius(22).enabled(!this.busy)
        .backgroundColor($r('app.color.summary')).fontColor($r('app.color.main_text'))
        .onClick(() => { void this.openAlbumPermissionSettings(ALBUM_READ_PERMISSION); })
    }
    if (this.albumWriteUnavailable) {
      Text('此安装包缺少保存和移动照片所需的图库权限。 (｡•ᴗ•｡)')
        .fontSize(13).fontColor($r('app.color.secondary_text')).width('100%')
    }
    if (this.needsTrashPermission) {
      Text('保存目标副本、将原图移入最近删除，需要图库修改权限。 (｡•̀ ω •́｡)')
        .fontSize(13).fontColor($r('app.color.secondary_text')).width('100%')
      Button('允许保存和移动照片').width('100%').height(44).borderRadius(22).enabled(!this.busy)
        .backgroundColor($r('app.color.summary')).fontColor($r('app.color.main_text'))
        .onClick(() => { void this.openAlbumPermissionSettings(TRASH_PERMISSION); })
    }
  }

  @Builder
  archivedBanner() {
    Row({ space: 12 }) {
      Image($r('app.media.photosort_icon')).width(36).height(36).borderRadius(10)
        .draggable(false).accessibilityLevel('no')
      Text('✓ 已归档 ' + this.archivedBannerCount + ' 张。 (ﾉ´ヮ`)ﾉ').layoutWeight(1)
        .fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.success_text'))
      Button('×').width(44).height(44).fontSize(22).backgroundColor(Color.Transparent)
        .fontColor($r('app.color.main_text')).accessibilityText('关闭归档提示')
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.9 })
        .onClick(() => {
          this.getUIContext().animateTo({ duration: 160, curve: Curve.EaseIn }, () => { this.archivedBannerCount = 0; });
        })
    }
    .width('100%').constraintSize({ maxWidth: 720 })
    .padding({ left: 12, right: 4, top: 4, bottom: 4 })
    .borderRadius(18).backgroundColor($r('app.color.panel'))
    .border({ width: 1, color: $r('app.color.outline') })
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        Column() {
          Button('↶  撤销上一次改组' + (this.regroupHistory.length > 0 ? ' · ' + this.regroupHistory.length : ''), { type: ButtonType.Normal }).height(44)
            .width('100%').constraintSize({ maxWidth: 688 }).margin({ top: 8, left: 16, right: 16 })
            .borderRadius(22).border({ width: 1, color: this.regroupHistory.length > 0 ? $r('app.color.accent') : $r('app.color.outline') })
            .backgroundColor($r('app.color.panel')).fontColor($r('app.color.main_text')).fontSize(15)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
            .enabled(this.regroupHistory.length > 0 && !this.busy && this.movingUri.length === 0)
            .onClick(() => { this.undoRegroup(); })
        }
        if (this.archivedBannerCount > 0) {
          Column() { this.archivedBanner() }
            .width('100%').padding({ left: 16, right: 16, top: 8, bottom: 6 })
            .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -10 }))
              .animation({ duration: 200, curve: Curve.FastOutSlowIn }))
        }
        List({ space: 8, scroller: this.listScroller }) {
          ListItem() { this.controls() }
          LazyForEach(this.rows, (row: PhotoRow) => {
            ListItem() {
              if (row.uri.length === 0) {
                this.groupHeader(row)
              } else {
                this.photoRow(row)
              }
            }
            .opacity(this.resultsVisible ? 1 : 0)
            .translate({ y: this.resultsVisible ? 0 : 10 })
          }, (row: PhotoRow) => row.key())
          ListItem() {
            Column({ space: 8 }) {
              this.feedbackLink('在github中向开发者反馈意见！(=^･ω･^=)（点击文字跳转）',
                '在 GitHub 中向开发者反馈意见，打开外部网页', () => { void this.openProjectFeedback(); })
              this.feedbackLink('在华为应用市场中向开发者反馈意见！(◍•ᴗ•◍)（点击文字跳转）',
                '在华为应用市场中向开发者反馈意见，打开评论页面', () => { void this.openMarketFeedback(); })
            }
            .width('100%').margin({ top: 8, bottom: 6 })
          }
        }
        .cachedCount(6).layoutWeight(1)
        .padding({ left: 16, right: 16, bottom: 12 }).constraintSize({ maxWidth: 720 }).width('100%')
        .bindContentCover(this.previewVisible, this.photoPreview(), {
          modalTransition: ModalTransition.ALPHA,
          onDisappear: () => {
            this.previewVisible = false;
            this.previewTotal = 0;
            this.previewRows.update([]);
          }
        })
        if (this.selectionGroup.length > 0) {
          Column({ space: 8 }) {
            this.albumPermissionActions()
            if (this.selectionGroup === REVIEW_CATEGORY) {
              Select(this.regroupOptions()).value('改组已选 · ' + this.checkedUris.length).width('100%')
                .enabled(!this.busy && this.checkedUris.length > 0)
                .backgroundColor($r('app.color.summary')).font({ size: 14 })
                .onSelect((_index, value) => { this.reclassifyChecked(value); })
            }
            Row({ space: 12 }) {
              Button('取消').height(44).borderRadius(22).enabled(!this.busy).backgroundColor($r('app.color.summary'))
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.95 })
                .fontColor($r('app.color.main_text')).onClick(() => { this.clearSelection(); })
              Button('归档已选 · ' + this.checkedUris.length).height(44).borderRadius(22).layoutWeight(1)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
                .enabled(!this.busy && this.checkedUris.length > 0).backgroundColor($r('app.color.accent'))
                .fontColor($r('app.color.on_accent')).onClick(() => { this.openArchivePicker(); })
            }.width('100%')
          }
          .width('100%').constraintSize({ maxWidth: 720 }).padding({ left: 16, right: 16, top: 12, bottom: 10 })
          .backgroundColor($r('app.color.panel'))
          .borderRadius({ topLeft: 22, topRight: 22 })
          .shadow({ radius: 20, color: $r('app.color.bar_shadow'), offsetY: -4 })
          .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: 24 }))
            .animation({ duration: 200, curve: Curve.FastOutSlowIn }))
        } else if (this.trashCount() > 0 || this.groups.some(group => group.uris.length > 0)) {
          Column({ space: 8 }) {
            if (this.groups.some(group => group.name !== TRASH_CATEGORY && group.uris.length > 0)) {
              Row({ space: 8 }) {
                Button(this.albumNames.length > 0 ? '刷新相册' : '读取已有相册').height(44).borderRadius(22).layoutWeight(1)
                  .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
                  .enabled(!this.busy).backgroundColor($r('app.color.summary')).fontColor($r('app.color.main_text'))
                  .onClick(() => { void this.loadExistingAlbums(); })
                if (this.mappedCount() > 0) {
                  Button('批量移动 · ' + this.mappedCount()).height(44).borderRadius(22).layoutWeight(1)
                    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
                    .enabled(!this.busy).backgroundColor($r('app.color.accent')).fontColor($r('app.color.on_accent'))
                    .onClick(() => { void this.archiveToExisting(true); })
                }
              }.width('100%')
              this.albumReadPermissionHelp()
            }
            this.albumPermissionActions()
            if (this.trashCount() > 0) {
              Button('移到最近删除 · ' + this.trashCount()).width('100%').height(44).borderRadius(22).enabled(!this.busy)
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
                .backgroundColor($r('app.color.danger_surface')).fontColor($r('app.color.danger_text'))
                .onClick(() => { this.confirmTrash(); })
            }
          }
          .width('100%').constraintSize({ maxWidth: 720 }).padding({ left: 16, right: 16, top: 12, bottom: 10 })
          .backgroundColor($r('app.color.panel'))
          .borderRadius({ topLeft: 22, topRight: 22 })
          .shadow({ radius: 20, color: $r('app.color.bar_shadow'), offsetY: -4 })
          .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: 24 }))
            .animation({ duration: 200, curve: Curve.FastOutSlowIn }))
        }
    }
    .width('100%').height('100%').backgroundColor($r('app.color.canvas'))
    if (this.archiving && this.moveDeleteNoticeCount === 0) {
      Column({ space: 10 }) {
        LoadingProgress().width(40).height(40).color($r('app.color.accent'))
        Text(this.archiveStage).fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.main_text'))
        Text('已检查 ' + this.archiveDone + ' / ' + this.archiveTotal + ' 张 · 请稍候 (｡•ᴗ•｡)').fontSize(13)
          .fontColor($r('app.color.secondary_text'))
        Text('照片较大或包含动态视频时，复制与校验会花些时间。').fontSize(12)
          .fontColor($r('app.color.secondary_text'))
      }.padding(20).borderRadius(24).backgroundColor($r('app.color.panel'))
        .border({ width: 1, color: $r('app.color.outline') }).width('88%').constraintSize({ maxWidth: 520 })
        .align(Alignment.Center).shadow({ radius: 18, color: $r('app.color.bar_shadow') })
        .transition(TransitionEffect.OPACITY.animation({ duration: 180 }))
        .accessibilityText(this.archiveStage + '，已检查' + this.archiveDone + '张')
    }
    if (this.moveDeleteNoticeCount > 0) {
      Stack({ alignContent: Alignment.Top }) {
      Row({ space: 12 }) {
        Image($r('app.media.photosort_icon')).width(46).height(46).borderRadius(13).draggable(false)
          .border({ width: 1, color: $r('app.color.move_notice_border') })
          .shadow({ radius: 14, color: $r('app.color.move_notice_icon_glow') })
          .accessibilityLevel('no')
        Column({ space: 5 }) {
          Text('系统“删除”是在完成移动').fontSize(17).fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.move_notice_title'))
          Text('已校验 ' + this.moveDeleteNoticeCount + ' 张目标副本。确认后原图进入「最近删除」，目标副本保留。 (｡•ᴗ-)')
            .fontSize(14).fontColor($r('app.color.move_notice_body'))
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      }
      .width('100%').padding(16)
      Row() {}
        .width('88%').height(1).position({ x: '6%', y: 2 })
        .linearGradient({ angle: 90, colors: [['#00FFFFFF', 0], ['#D0D9FFEC', 0.5], ['#00FFFFFF', 1]] })
        .accessibilityLevel('no')
      }
      .width('92%').constraintSize({ maxWidth: 680 }).borderRadius(20)
      .linearGradient({ angle: 140, colors: [[$r('app.color.move_notice_start'), 0], [$r('app.color.move_notice_end'), 1]] })
      .border({ width: 2, color: $r('app.color.move_notice_border') })
      .shadow({ radius: 22, color: $r('app.color.move_notice_glow'), offsetY: 4 })
      .position({ x: '4%', y: 12 }).zIndex(10).hitTestBehavior(HitTestMode.None)
      .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: -16 }))
        .animation({ duration: 180, curve: Curve.EaseOut }))
      .accessibilityGroup(true)
    }
    if (this.feedback.length > 0) {
      Row({ space: 10 }) {
        Image($r('app.media.photosort_icon')).width(28).height(28).borderRadius(9).draggable(false)
          .border({ width: 1.5, color: '#66FFFFFF' }).accessibilityLevel('no')
        Text(this.feedback).fontSize(14).fontColor($r('app.color.on_accent')).maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
      }
      .padding({ left: 12, right: 18, top: 11, bottom: 11 }).borderRadius(24)
      .constraintSize({ maxWidth: '88%' }).margin({ bottom: 78 }).backgroundColor($r('app.color.accent'))
      .shadow({ radius: 18, color: $r('app.color.accent_shadow'), offsetY: 6 })
      .hitTestBehavior(HitTestMode.None)
      .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: 14 }))
        .combine(TransitionEffect.scale({ x: 0.96, y: 0.96 })))
    }
    }
    .width('100%').height('100%')
    .bindSheet(this.albumSheetVisible, this.archivePicker(), {
      height: SheetSize.FIT_CONTENT,
      backgroundColor: $r('app.color.panel'),
      onDisappear: () => { this.albumSheetVisible = false; }
    })
  }
}
