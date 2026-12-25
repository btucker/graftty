import { describe, expect, it } from 'vitest';
import { dominantHue } from './hue';

const RED = [220, 40, 40, 255];
const WHITE = [255, 255, 255, 255];
const INK = [36, 36, 44, 255];
const times = (count: number, pixel: number[]) => Array.from({ length: count }, () => pixel).flat();

describe('the hue a picture lends its worktree', () => {
  it('is that of its strong colours, however much outline surrounds them', () => {
    const alone = dominantHue(RED)!;
    expect(alone).toBeGreaterThan(20);
    expect(alone).toBeLessThan(35);
    expect(dominantHue([...times(50, WHITE), ...times(20, INK), ...times(5, RED)])).toBeCloseTo(alone, 0);
  });

  it('ignores faint edges, and is nothing for a gray or empty picture', () => {
    expect(dominantHue([220, 40, 40, 40])).toBeNull();
    expect(dominantHue([...times(9, WHITE), ...times(9, [128, 128, 128, 255])])).toBeNull();
    expect(dominantHue([])).toBeNull();
  });
});
