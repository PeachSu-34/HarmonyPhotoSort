import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { mindSporeLite } from '@kit.MindSporeLiteKit';
import { CategoryRule, contentCategory, looksLikeClassSchedule, looksLikeFormulaStrip, REVIEW_CATEGORY, wallpaperCategory } from './CategoryRules';
import { LocalAnimeWallpaper } from './LocalAnimeWallpaper';
import {
  animeArtworkScore, ANIME_THRESHOLD, captionLength, everydayScene, everydaySubtype, fitsWallpaper, fitsWallpaperSize,
  hasAnimeEvidence, hasReactionEvidence, hasSoftEdges,
  isOtherPhoto, looksLikeAnimeCollage, looksLikeHandwrittenNotes, looksLikeReaction, looksLikeSceneMeme, looksLikeSquareSticker,
  matchesAnimeWallpaper, photographicScene, wallpaperThreshold
} from './WallpaperRules';

const MODEL_RESOURCE = 'photosort_model/mobilenetv2.ms';
const MODEL_SIZE = 224;
const LABEL_COUNT = 1001;
const NOTES_TEXT_LIMIT = 850;
// ImageNet indexes for alp, cliff, coral reef, geyser, lakeside, promontory, sandbar, seashore, valley and volcano.
const LANDSCAPE_LABELS = new Set<number>([971, 973, 974, 975, 976, 977, 978, 979, 980, 981]);

async function readFullFrame(source: image.ImageSource, size: image.Size): Promise<Uint8Array> {
  const scale = MODEL_SIZE / Math.max(size.width, size.height);
  const frame = await source.createPixelMap({
    desiredSize: { width: Math.max(1, Math.round(size.width * scale)), height: Math.max(1, Math.round(size.height * scale)) },
    desiredPixelFormat: image.PixelMapFormat.RGBA_8888
  });
  try {
    const frameSize = (await frame.getImageInfo()).size;
    if (frameSize.width > MODEL_SIZE || frameSize.height > MODEL_SIZE) {
      throw new Error('全图复判尺寸不正确');
    }
    const data = new Uint8Array(frame.getPixelBytesNumber());
    await frame.readPixelsToBuffer(data.buffer);
    const stride = frame.getBytesNumberPerRow();
    const rgba = new Uint8Array(MODEL_SIZE * MODEL_SIZE * 4);
    rgba.fill(122);
    const x = Math.floor((MODEL_SIZE - frameSize.width) / 2);
    const y = Math.floor((MODEL_SIZE - frameSize.height) / 2);
    for (let row = 0; row < frameSize.height; row++) {
      const start = row * stride;
      rgba.set(data.subarray(start, start + frameSize.width * 4), ((y + row) * MODEL_SIZE + x) * 4);
    }
    return rgba;
  } finally {
    await frame.release();
  }
}

export class SceneMatch {
  readonly category: string;
  readonly hint: string;

  constructor(category: string, hint: string = '') {
    this.category = category;
    this.hint = hint;
  }
}

export class LocalPhotoScene {
  private loadingModel?: Promise<mindSporeLite.Model>;
  private readonly landscapeCategory: string;
  private readonly animeCategory: string;
  private readonly naturalWallpaperCategory: string;
  private readonly portraitWallpaperCategory: string;
  private readonly reactionCategory: string;
  private readonly notesCategory: string;
  private readonly portraitCategory: string;
  private readonly animeContentCategory: string;
  private readonly everydayCategories: Map<string, SceneMatch>;
  private readonly anime = new LocalAnimeWallpaper();
  private animeUnavailable: boolean = false;

  constructor(rules: CategoryRule[]) {
    this.landscapeCategory = contentCategory(rules, 'landscape');
    this.animeCategory = wallpaperCategory(rules, 'anime');
    this.naturalWallpaperCategory = wallpaperCategory(rules, 'landscape', this.landscapeCategory.length === 0);
    this.portraitWallpaperCategory = wallpaperCategory(rules, 'portrait');
    this.reactionCategory = contentCategory(rules, 'reaction');
    this.notesCategory = contentCategory(rules, 'notes') ||
      (rules.some(rule => rule.useDefaults && rule.name === '知识') ? '知识' : '');
    this.portraitCategory = contentCategory(rules, 'portrait');
    this.animeContentCategory = contentCategory(rules, 'anime');
    this.everydayCategories = new Map<string, SceneMatch>([
      ['pet', new SceneMatch(contentCategory(rules, 'pet'), '识别到宠物照片')],
      ['food', new SceneMatch(contentCategory(rules, 'food'), '识别到食物或饮品')],
      ['plant', new SceneMatch(contentCategory(rules, 'plant'), '识别到花草植物')],
      ['transport', new SceneMatch(contentCategory(rules, 'transport'), '识别到交通工具')],
      ['city', new SceneMatch(contentCategory(rules, 'city'), '识别到城市建筑')],
      ['cat', new SceneMatch(contentCategory(rules, 'cat'), '识别到猫咪')],
      ['dog', new SceneMatch(contentCategory(rules, 'dog'), '识别到狗狗')],
      ['rabbit', new SceneMatch(contentCategory(rules, 'rabbit'), '识别到兔子')],
      ['dessert', new SceneMatch(contentCategory(rules, 'dessert'), '识别到甜点')]
    ]);
  }

  private matchEveryday(scores: Float32Array): SceneMatch | undefined {
    const kind = everydayScene(scores);
    const specific = this.everydayCategories.get(everydaySubtype(scores, kind));
    if (specific !== undefined && specific.category.length > 0) {
      return specific;
    }
    const general = this.everydayCategories.get(kind);
    return general !== undefined && general.category.length > 0 ? general : undefined;
  }

  private canMatchEveryday(textLength: number): boolean {
    return textLength <= 25 && Array.from(this.everydayCategories.values()).some(match => match.category.length > 0);
  }

  private canMatchVisualContent(textLength: number): boolean {
    return textLength <= 13 && (this.portraitCategory.length > 0 || this.animeContentCategory.length > 0);
  }

  shouldAnalyze(textLength: number): boolean {
    return this.canMatchVisualContent(textLength) || this.canMatchEveryday(textLength) ||
      (this.notesCategory.length > 0 && textLength <= NOTES_TEXT_LIMIT) ||
      (this.reactionCategory.length > 0 && textLength <= 260) ||
      (this.landscapeCategory.length > 0 && textLength <= 45) ||
      (this.hasWallpaperCategory() && textLength <= 55);
  }

  hasWallpaperCategory(): boolean {
    return this.animeCategory.length > 0 || this.naturalWallpaperCategory.length > 0 ||
      this.portraitWallpaperCategory.length > 0;
  }

  async classify(context: common.UIAbilityContext, uri: string, text: string, screenshot: boolean): Promise<SceneMatch> {
    const file = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
    let source: image.ImageSource | undefined;
    let pixels: image.PixelMap | undefined;
    try {
      source = image.createImageSource(file.fd);
      const size = (await source.getImageInfo()).size;
      const textLength = captionLength(text);
      const tryNotes = this.notesCategory.length > 0 && textLength <= NOTES_TEXT_LIMIT && !looksLikeClassSchedule(text);
      const tryVisualContent = this.canMatchVisualContent(textLength);
      const tryEveryday = this.canMatchEveryday(textLength) && !screenshot;
      if (tryNotes && size.height <= 200 && size.width / size.height >= 3.8 && looksLikeFormulaStrip(text)) {
        return new SceneMatch(this.notesCategory, '检测到裁切后的数学公式');
      }
      const wallpaperSize = !screenshot && fitsWallpaperSize(size.width, size.height);
      const fits = wallpaperSize && this.hasWallpaperCategory() && fitsWallpaper(size.width, size.height, textLength);
      const collage = wallpaperSize && this.animeCategory.length > 0 && textLength >= 14 && textLength <= 55;
      const tryReaction = this.reactionCategory.length > 0 || (this.animeCategory.length > 0 && wallpaperSize);
      const tryLandscape = this.landscapeCategory.length > 0 && textLength <= 13 && !screenshot;
      if (!fits && !tryReaction && !tryLandscape && !tryNotes && !tryVisualContent && !tryEveryday) {
        return new SceneMatch(REVIEW_CATEGORY, screenshot ? '截图不归入壁纸' : this.wallpaperHint(size.width, size.height, 0, false));
      }
      const edge = Math.min(size.width, size.height);
      pixels = await source.createPixelMap({
        desiredSize: { width: MODEL_SIZE, height: MODEL_SIZE },
        desiredRegion: {
          x: Math.floor((size.width - edge) / 2), y: Math.floor((size.height - edge) / 2),
          size: { width: edge, height: edge }
        },
        cropAndScaleStrategy: image.CropAndScaleStrategy.CROP_FIRST,
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888
      });
      const pixelSize = (await pixels.getImageInfo()).size;
      if (pixelSize.width !== MODEL_SIZE || pixelSize.height !== MODEL_SIZE) {
        throw new Error('图像模型输入尺寸不正确');
      }
      const rgba = new Uint8Array(pixels.getPixelBytesNumber());
      await pixels.readPixelsToBuffer(rgba.buffer);
      let animeScore = 0;
      let cutoff = wallpaperThreshold(size.width, size.height);
      if (!this.animeUnavailable) {
        try {
          const scores = await this.anime.rank(context, rgba);
          animeScore = animeArtworkScore(scores);
          if (tryNotes && looksLikeHandwrittenNotes(scores)) {
            return new SceneMatch(this.notesCategory, '画面有手写知识笔记线索');
          }
          const everyday = tryEveryday ? this.matchEveryday(scores) : undefined;
          if (everyday !== undefined) {
            return everyday;
          }
          if (textLength <= 16 && isOtherPhoto(scores)) {
            return new SceneMatch(REVIEW_CATEGORY, '画面与当前分类匹配不足');
          }
          const soft = hasSoftEdges(rgba, MODEL_SIZE);
          cutoff += soft ? 0.04 : 0;
          const match = this.matchArtwork(scores, rgba, size, textLength, wallpaperSize, soft, fits, cutoff, tryReaction,
            tryLandscape);
          if (match !== undefined) {
            return match;
          }
          const maybeReaction = tryReaction && textLength > 0 && textLength <= 260 && hasReactionEvidence(scores);
          const ratio = Math.max(size.width, size.height) / edge;
          const retryWallpaper = ratio >= 1.30 && (fits || tryVisualContent || tryEveryday);
          if (retryWallpaper || (collage && animeScore >= 0.60) || (ratio >= 1.24 && (maybeReaction || tryLandscape))) {
            try {
              const fullFrame = await readFullFrame(source, size);
              const full = await this.anime.rank(context, fullFrame);
              const fullEveryday = tryEveryday ? this.matchEveryday(full) : undefined;
              if (fullEveryday !== undefined) {
                return new SceneMatch(fullEveryday.category, fullEveryday.hint + ' · 全图复判');
              }
              const retry = this.matchArtwork(full, fullFrame, size, textLength, wallpaperSize, soft, fits, cutoff,
                tryReaction, tryLandscape);
              if (retry !== undefined && (!this.isAnimeCategory(retry.category) || hasAnimeEvidence(scores))) {
                return new SceneMatch(retry.category, retry.hint + ' · 全图复判');
              }
              animeScore = Math.max(animeScore, animeArtworkScore(full));
            } catch (_error) {
              // Use the center analysis if this decoder does not support a full-frame preview.
            }
          }
        } catch (_error) {
          this.animeUnavailable = true;
        }
      }
      const reviewHint = screenshot ? '截图不归入壁纸' : this.wallpaperHint(size.width, size.height, animeScore, fits, cutoff);
      if (!tryLandscape && (this.naturalWallpaperCategory.length === 0 || !fits)) {
        return new SceneMatch(REVIEW_CATEGORY, reviewHint);
      }
      if (this.loadingModel === undefined) {
        this.loadingModel = context.resourceManager.getRawFileContent(MODEL_RESOURCE)
          .then(bytes => mindSporeLite.loadModelFromBuffer(new Uint8Array(bytes).buffer, {
            target: ['cpu'],
            cpu: { threadNum: 2 }
          }));
      }
      const model = await this.loadingModel;
      const inputs = model.getInputs();
      const shape = inputs[0]?.shape;
      if (inputs.length !== 1 || inputs[0].dtype !== mindSporeLite.DataType.NUMBER_TYPE_FLOAT32 ||
        !shape || shape.length !== 4 || shape[0] !== 1 || shape[1] !== MODEL_SIZE ||
        shape[2] !== MODEL_SIZE || shape[3] !== 3) {
        throw new Error('图像模型输入格式不受支持');
      }
      const input = inputs[0];
      const rgb = new Float32Array(MODEL_SIZE * MODEL_SIZE * 3);
      for (let channel = 0, pixel = 0; channel < rgb.length; channel += 3, pixel += 4) {
        rgb[channel] = rgba[pixel] / 127.5 - 1;
        rgb[channel + 1] = rgba[pixel + 1] / 127.5 - 1;
        rgb[channel + 2] = rgba[pixel + 2] / 127.5 - 1;
      }
      input.setData(rgb.buffer);
      const outputs = await model.predict(inputs);
      if (outputs.length !== 1 || outputs[0].dtype !== mindSporeLite.DataType.NUMBER_TYPE_FLOAT32 ||
        outputs[0].elementNum !== LABEL_COUNT) {
        throw new Error('图像模型输出格式不受支持');
      }
      const scores = new Float32Array(outputs[0].getData());
      let strongest = 0;
      let landscapeScore = 0;
      for (let index = 0; index < scores.length; index++) {
        if (scores[index] > scores[strongest]) {
          strongest = index;
        }
        if (LANDSCAPE_LABELS.has(index)) {
          landscapeScore += scores[index];
        }
      }
      if (!LANDSCAPE_LABELS.has(strongest) || (scores[strongest] < 0.28 &&
        (scores[strongest] < 0.18 || landscapeScore < 0.5))) {
        return new SceneMatch(REVIEW_CATEGORY, reviewHint);
      }
      if (fits && this.naturalWallpaperCategory.length > 0) {
        return new SceneMatch(this.naturalWallpaperCategory, '识别到风景，符合壁纸尺寸');
      }
      return tryLandscape ? new SceneMatch(this.landscapeCategory, '识别到自然风景') :
        new SceneMatch(REVIEW_CATEGORY, reviewHint);
    } finally {
      try {
        await pixels?.release();
      } finally {
        try {
          await source?.release();
        } finally {
          await fileIo.close(file);
        }
      }
    }
  }

  private isAnimeCategory(category: string): boolean {
    return category === this.animeCategory || category === this.animeContentCategory;
  }

  private matchArtwork(scores: Float32Array, rgba: Uint8Array, size: image.Size, textLength: number, wallpaperSize: boolean,
    soft: boolean, fits: boolean, cutoff: number, tryReaction: boolean, tryLandscape: boolean): SceneMatch | undefined {
    const compact = Math.max(size.width, size.height) <= 960;
    const squareSticker = tryReaction && textLength <= 2 &&
      Math.abs(size.width / size.height - 1) <= 0.05 && looksLikeSquareSticker(scores, rgba, MODEL_SIZE);
    const sceneMeme = tryReaction && textLength <= 260 && looksLikeSceneMeme(scores, textLength, wallpaperSize, compact);
    if (squareSticker || sceneMeme ||
      (tryReaction && textLength <= 75 && looksLikeReaction(scores, textLength, wallpaperSize, soft, compact))) {
      let hint = textLength >= 4 ? '画面和文字有表情或对白线索' : '画面有表情包线索';
      if (!wallpaperSize) {
        hint += ' · 非壁纸尺寸';
      }
      if (soft) {
        hint += ' · 画面偏模糊';
      }
      return this.reactionCategory.length > 0 ? new SceneMatch(this.reactionCategory, hint) :
        new SceneMatch(REVIEW_CATEGORY, '疑似聊天表情，建议手动确认');
    }
    if (wallpaperSize && this.animeCategory.length > 0 &&
      looksLikeAnimeCollage(scores, textLength)) {
      return new SceneMatch(this.animeCategory, '动漫拼贴 · 符合壁纸尺寸');
    }
    if (fits && this.animeCategory.length > 0 && matchesAnimeWallpaper(scores, cutoff, textLength)) {
      return new SceneMatch(this.animeCategory, size.width < size.height ?
        '动漫插画 · 符合手机壁纸尺寸' : '动漫插画 · 符合电脑壁纸尺寸');
    }
    if (this.animeContentCategory.length > 0 && textLength <= 13 &&
      matchesAnimeWallpaper(scores, ANIME_THRESHOLD + (soft ? 0.08 : 0.04), Math.max(1, textLength))) {
      return new SceneMatch(this.animeContentCategory, '识别到动漫插画');
    }
    if (fits || tryLandscape || this.canMatchVisualContent(textLength)) {
      const scene = photographicScene(scores);
      if (fits && scene === 'portrait' && this.portraitWallpaperCategory.length > 0) {
        return new SceneMatch(this.portraitWallpaperCategory, '真人摄影 · 符合壁纸尺寸');
      }
      if (scene === 'portrait' && this.portraitCategory.length > 0 && textLength <= 13) {
        return new SceneMatch(this.portraitCategory, '识别到真人摄影');
      }
      if (scene === 'landscape') {
        if (fits && this.naturalWallpaperCategory.length > 0) {
          return new SceneMatch(this.naturalWallpaperCategory, '自然风景 · 符合壁纸尺寸');
        }
        if (tryLandscape) {
          return new SceneMatch(this.landscapeCategory, '识别到自然风景');
        }
      }
    }
    return undefined;
  }

  private wallpaperHint(width: number, height: number, score: number, fits: boolean,
    cutoff: number = ANIME_THRESHOLD): string {
    if (this.animeCategory.length === 0) {
      return '';
    }
    if (fits) {
      return this.animeUnavailable ? '动漫识别暂不可用' :
        '动漫得分 ' + Math.floor(score * 100) + '/100，门槛 ' + Math.round(cutoff * 100) +
          (score >= cutoff ? ' · 其他画面线索仍有冲突' : '');
    }
    return fitsWallpaperSize(width, height) ? '文字较多，跳过壁纸判断' :
      '壁纸尺寸或比例不符（' + width + ' × ' + height + '）';
  }
}
