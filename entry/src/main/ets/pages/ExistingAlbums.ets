import { dataSharePredicates } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { cameraInteropVersionOffset } from './CameraJpegIntegrity';

export class AlbumArchiveResult {
  readonly confirmed: Set<string> = new Set<string>();
  readonly copiedAndVerified: Map<string, string> = new Map<string, string>();

  issue: string = '';
}

async function saveMoveTrace(context: common.UIAbilityContext | undefined, lines: string[]): Promise<void> {
  if (context?.applicationInfo?.debug !== true) {
    return;
  }
  try {
    const file = await fileIo.open(context.filesDir + '/photosort-move-diagnostics.txt',
      fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.APPEND);
    try {
      await fileIo.write(file.fd, Date.now() + '\n' + lines.join('\n') + '\n');
    } finally {
      await fileIo.close(file);
    }
  } catch (error) {
    // Diagnostic failures must not change whether an original can be removed.
  }
}

function byUri(uri: string): photoAccessHelper.FetchOptions {
  const predicates = new dataSharePredicates.DataSharePredicates();
  predicates.equalTo(photoAccessHelper.PhotoKeys.URI, uri);
  return { fetchColumns: [photoAccessHelper.PhotoKeys.SIZE, photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE], predicates };
}

async function digestPhoto(uri: string): Promise<string> {
  const digest = cryptoFramework.createMd('SHA256');
  const file = await fileIo.open(uri, fileIo.OpenMode.READ_ONLY);
  try {
    const buffer = new ArrayBuffer(128 * 1024);
    let offset = 0;
    let count = await fileIo.read(file.fd, buffer);
    while (count > 0) {
      if (offset === 0) {
        const position = cameraInteropVersionOffset(new Uint8Array(buffer, 0, count));
        if (position >= 0) {
          new Uint8Array(buffer, position, 4).set([0x30, 0x31, 0x30, 0x30]);
        }
      }
      await digest.update({ data: new Uint8Array(buffer, 0, count) });
      offset += count;
      count = await fileIo.read(file.fd, buffer);
    }
    if (offset === 0) {
      throw new Error('无法读取照片内容，已跳过复制。');
    }
    return Array.from((await digest.digest()).data).join(',');
  } finally {
    await fileIo.close(file);
  }
}

function comparableSize(asset: photoAccessHelper.PhotoAsset): number {
  const size = Number(asset.get(photoAccessHelper.PhotoKeys.SIZE));
  return Number.isSafeInteger(size) && size > 0 ? size : 0;
}

async function movingPhoto(context: common.UIAbilityContext,
  asset: photoAccessHelper.PhotoAsset): Promise<photoAccessHelper.MovingPhoto> {
  return new Promise<photoAccessHelper.MovingPhoto>((resolve, reject) => {
    let requestId = '';
    let expired = false;
    const timer = setTimeout(() => {
      expired = true;
      if (requestId.length > 0) {
        void photoAccessHelper.MediaAssetManager.cancelRequest(context, requestId).catch(() => {});
      }
      reject(new Error('读取动态照片超时，原图已保留。'));
    }, 30000);
    photoAccessHelper.MediaAssetManager.requestMovingPhoto(context, asset,
      { deliveryMode: photoAccessHelper.DeliveryMode.HIGH_QUALITY_MODE }, {
        onDataPrepared: (photo: photoAccessHelper.MovingPhoto): void => {
          if (expired) {
            return;
          }
          clearTimeout(timer);
          if (photo === undefined) {
            reject(new Error('无法读取动态照片的完整资源，原图已保留。'));
          } else {
            resolve(photo);
          }
        }
      }).then(id => {
        requestId = id;
        if (expired) {
          void photoAccessHelper.MediaAssetManager.cancelRequest(context, requestId).catch(() => {});
        }
      }).catch((error: BusinessError) => {
        clearTimeout(timer);
        reject(error);
      });
  });
}

async function digestMovingResource(photo: photoAccessHelper.MovingPhoto,
  type: photoAccessHelper.ResourceType): Promise<string> {
  const bytes = await new Promise<ArrayBuffer>((resolve, reject) => {
    const timer = setTimeout(() => {
      reject(new Error('读取动态照片资源超时，原图已保留。'));
    }, 30000);
    photo.requestContent(type).then(data => {
      clearTimeout(timer);
      resolve(data);
    }).catch((error: BusinessError) => {
      clearTimeout(timer);
      reject(error);
    });
  });
  if (bytes.byteLength === 0) {
    throw new Error('动态照片的画面或视频资源为空，原图已保留。');
  }
  const digest = cryptoFramework.createMd('SHA256');
  await digest.update({ data: new Uint8Array(bytes) });
  return bytes.byteLength + ':' + Array.from((await digest.digest()).data).join(',');
}

async function digestAsset(asset: photoAccessHelper.PhotoAsset, context?: common.UIAbilityContext): Promise<string> {
  if (asset.get(photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE) !== photoAccessHelper.PhotoSubtype.MOVING_PHOTO) {
    return 'image:' + await digestPhoto(asset.uri);
  }
  if (context === undefined) {
    throw new Error('无法完整校验动态照片，原图已保留。');
  }
  // Hash the actual JPEG file. MovingPhoto image exports may retain a converted/cache version of EXIF.
  const still = await digestPhoto(asset.uri);
  const photo = await movingPhoto(context, asset);
  const video = await digestMovingResource(photo, photoAccessHelper.ResourceType.VIDEO_RESOURCE);
  return 'moving:' + still + '/' + video;
}

async function inAlbum(album: photoAccessHelper.Album, uri: string): Promise<boolean> {
  const exact = await album.getAssets(byUri(uri));
  try {
    return exact.getCount() > 0;
  } finally {
    exact.close();
  }
}

function assetIdentity(uri: string): string {
  const match = /^file:\/\/media\/Photo\/(\d+)(?:[/?#]|$)/i.exec(uri);
  return match?.[1] ?? uri;
}

async function hasIndependentCopy(album: photoAccessHelper.Album, asset: photoAccessHelper.PhotoAsset,
  size: number, sourceDigest: string, protectedAssets: Set<string>, context?: common.UIAbilityContext,
  trace?: string[]): Promise<boolean> {
  const predicates = new dataSharePredicates.DataSharePredicates();
  predicates.equalTo(photoAccessHelper.PhotoKeys.SIZE, size);
  predicates.equalTo(photoAccessHelper.PhotoKeys.PHOTO_TYPE, asset.photoType);
  if (asset.get(photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE) === photoAccessHelper.PhotoSubtype.MOVING_PHOTO) {
    predicates.equalTo(photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE, photoAccessHelper.PhotoSubtype.MOVING_PHOTO);
  } else {
    predicates.notEqualTo(photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE, photoAccessHelper.PhotoSubtype.MOVING_PHOTO);
  }
  const candidates = await album.getAssets({
    fetchColumns: [photoAccessHelper.PhotoKeys.SIZE, photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE], predicates
  });
  try {
    const count = candidates.getCount();
    trace?.push('candidate query size=' + size + ' count=' + count);
    if (count <= 0) {
      return false;
    }


    for (let index = 0; index < count; index++) {
      const photo = index === 0 ? await candidates.getFirstObject() : await candidates.getNextObject();
      const identity = assetIdentity(photo.uri);
      trace?.push('candidate=' + photo.uri + ' size=' + photo.get(photoAccessHelper.PhotoKeys.SIZE) +
        ' subtype=' + photo.get(photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE));
      if (!protectedAssets.has(identity)) {
        const matches = sourceDigest === await digestAsset(photo, context);
        trace?.push('candidate resource digest matches=' + matches);
        if (matches) {
          return true;
        }
      }
    }
    return false;
  } finally {
    candidates.close();
  }
}

export class ExistingAlbums {
  // Re-read immediately before each system deletion request. Preparing other groups may take time.
  async verifyPreparedMove(helper: photoAccessHelper.PhotoAccessHelper, album: photoAccessHelper.Album,
    uris: string[], batchUris: string[], context?: common.UIAbilityContext): Promise<AlbumArchiveResult> {
    const result = new AlbumArchiveResult();
    if (album.albumType !== photoAccessHelper.AlbumType.USER ||
      album.albumSubtype !== photoAccessHelper.AlbumSubtype.USER_GENERIC) {
      result.issue = '目标相册不可用，原图已保留。';
      return result;
    }
    const protectedAssets = new Set(batchUris.map(uri => assetIdentity(uri)));
    for (const uri of Array.from(new Set<string>(uris))) {
      try {
        const photos = await helper.getAssets(byUri(uri));
        try {
          if (photos.getCount() <= 0) {
            result.issue = '部分原图无法访问，已保留在待处理。';
            continue;
          }
          const asset = await photos.getFirstObject();
          protectedAssets.add(assetIdentity(asset.uri));
          if (await inAlbum(album, asset.uri)) {
            result.confirmed.add(uri);
            continue;
          }
          const size = comparableSize(asset);
          if (size > 0 && await hasIndependentCopy(album, asset, size, await digestAsset(asset, context), protectedAssets, context)) {
            result.copiedAndVerified.set(uri, asset.uri);
          } else {
            result.issue = '删除前未能重新校验目标独立副本，原图已保留，可再次移动。';
          }
        } finally {
          photos.close();
        }
      } catch (error) {
        result.issue = '删除前校验失败，原图已保留。' + (error as BusinessError).message;
      }
    }
    return result;
  }

  async list(helper: photoAccessHelper.PhotoAccessHelper): Promise<photoAccessHelper.Album[]> {
    const albums = await helper.getAlbums(photoAccessHelper.AlbumType.USER, photoAccessHelper.AlbumSubtype.USER_GENERIC);
    try {
      return await albums.getAllObjects();
    } finally {
      albums.close();
    }
  }

  async prepareMove(helper: photoAccessHelper.PhotoAccessHelper, album: photoAccessHelper.Album,
    uris: string[], batchUris: string[], context?: common.UIAbilityContext, onProcessed?: (count: number) => void): Promise<AlbumArchiveResult> {
    const result = new AlbumArchiveResult();
    if (album.albumType !== photoAccessHelper.AlbumType.USER ||
      album.albumSubtype !== photoAccessHelper.AlbumSubtype.USER_GENERIC) {
      result.issue = '只能移动到图库中手动创建的用户相册。';
      return result;
    }
    const protectedAssets = new Set(batchUris.map(uri => assetIdentity(uri)));
    const trace: string[] = ['prepare target=' + album.albumUri];
    const uniqueUris = Array.from(new Set<string>(uris));
    let processed = 0;
    for (const uri of uniqueUris) {
      let stage = '读取原图';
      try {
        const photos = await helper.getAssets(byUri(uri));
        try {
          if (photos.getCount() <= 0) {
            result.issue = '部分原图无法访问。';
            continue;
          }
          const asset = await photos.getFirstObject();
          trace.push('source=' + asset.uri + ' size=' + asset.get(photoAccessHelper.PhotoKeys.SIZE) +
            ' subtype=' + asset.get(photoAccessHelper.PhotoKeys.PHOTO_SUBTYPE));
          protectedAssets.add(assetIdentity(asset.uri));
          if (await inAlbum(album, asset.uri)) {
            result.confirmed.add(uri);
            continue;
          }
          const size = comparableSize(asset);
          if (size === 0) {
            result.issue = '无法读取照片完整大小，原图已保留。';
            continue;
          }
          stage = '读取原图完整资源';
          const digest = await digestAsset(asset, context);
          trace.push('source resources read and hashed');
          stage = '查找已有目标副本';
          if (!await hasIndependentCopy(album, asset, size, digest, protectedAssets, context, trace)) {
            stage = '复制到目标相册';
            const change = new photoAccessHelper.MediaAlbumChangeRequest(album);
            change.addAssets([asset]);
            await helper.applyChanges(change);
            trace.push('addAssets succeeded');
          }
          stage = '校验目标副本';
          if (await hasIndependentCopy(album, asset, size, digest, protectedAssets, context, trace)) {
            result.copiedAndVerified.set(uri, asset.uri);
          } else {
            result.issue = '未能校验目标相册中的独立副本，原图已保留。';
          }
        } finally {
          photos.close();
        }
      } catch (error) {
        const failure = error as BusinessError;
        result.issue = stage + '失败，原图已保留。' + (failure.message ?? '') +
          (failure.code !== undefined ? '（' + failure.code + '）' : '');
        trace.push('ERROR stage=' + stage + ' code=' + failure.code + ' message=' + failure.message);
      } finally {
        processed++;
        onProcessed?.(processed);
      }
    }
    trace.push('verified=' + result.copiedAndVerified.size + ' issue=' + result.issue);
    await saveMoveTrace(context, trace);
    return result;
  }
}
