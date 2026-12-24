/** OKLab a and b of an sRGB colour with components from 0 to 1, as `OKLCHColor.oklab` on the host. */
function oklab(red: number, green: number, blue: number): [number, number] {
  const linear = (value: number) => {
    const v = Math.min(Math.max(value, 0), 1);
    return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4;
  };
  const [r, g, b] = [linear(red), linear(green), linear(blue)];
  const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
  const m = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
  const s = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
  return [1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s, 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s];
}

/**
 * The predominant hue in degrees, or null for a picture without one. Strong colours count for more, so a white
 * outline or dark ink does not matter (`OKLCHColor.dominantHue`). Canvas pixels have straight alpha.
 */
export function dominantHue(pixels: ArrayLike<number>): number | null {
  let [sumA, sumB, weight] = [0, 0, 0];
  for (let index = 0; index + 3 < pixels.length; index += 4) {
    const alpha = pixels[index + 3];
    if (alpha < 65) continue;
    const [a, b] = oklab(pixels[index] / 255, pixels[index + 1] / 255, pixels[index + 2] / 255);
    const chroma = Math.hypot(a, b);
    if (chroma <= 0.04) continue;
    const share = chroma * alpha / 255;
    sumA += a * share;
    sumB += b * share;
    weight += share;
  }
  if (weight === 0 || Math.hypot(sumA, sumB) / weight <= 0.02) return null;
  const hue = Math.atan2(sumB, sumA) * 180 / Math.PI;
  return hue < 0 ? hue + 360 : hue;
}

const SIDE = 32;

const hues = new Map<string, Promise<number | null>>();

function measure(key: string, draw: (context: CanvasRenderingContext2D) => Promise<void> | void): Promise<number | null> {
  let hue = hues.get(key);
  if (!hue) {
    hue = (async () => {
      const canvas = document.createElement('canvas');
      canvas.width = canvas.height = SIDE;
      const context = canvas.getContext('2d', { willReadFrequently: true });
      if (!context) return null;
      await draw(context);
      return dominantHue(context.getImageData(0, 0, SIDE, SIDE).data);
    })().catch(() => null); // A picture this browser cannot read has no wash.
    hues.set(key, hue);
  }
  return hue;
}

export const hueOfImage = (url: string) => measure(url, async (context) => {
  const image = new Image();
  image.src = url;
  await image.decode();
  context.drawImage(image, 0, 0, SIDE, SIDE);
});

export const hueOfEmoji = (emoji: string) => measure(emoji, (context) => {
  context.font = '24px "Apple Color Emoji", "Segoe UI Emoji", "Noto Color Emoji", sans-serif';
  context.textAlign = 'center';
  context.textBaseline = 'middle';
  context.fillText(emoji, SIDE / 2, SIDE / 2);
});
