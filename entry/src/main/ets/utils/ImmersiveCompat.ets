import { uiMaterial } from '@kit.ArkUI';

let supported: boolean | undefined = undefined;

/**
 * 当前设备是否支持沉浸光感材质（ImmersiveMaterial）。
 * 老设备不支持时，systemMaterial/弹窗默认沉浸材质的表面可能渲染为透明，
 * 调用方需在此值为 false 时回退到显式背景色。
 */
export function isImmersiveMaterialSupported(): boolean {
  if (supported === undefined) {
    try {
      supported = uiMaterial.isImmersiveMaterialSupported();
    } catch (_) {
      supported = false;
    }
  }
  return supported;
}
