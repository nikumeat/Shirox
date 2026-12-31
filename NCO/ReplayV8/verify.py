"""Check visible intervals independently of the Swift scene for this episode."""
import json
from math import floor, ceil


def count_at_samples(plans, frames, rate):
    delta = [0] * (frames + 2)
    for sprite in plans:
        if sprite['y'] >= 1080 or sprite['y'] + sprite['height'] <= 0:
            continue

        def visible(k):
            dt = k * rate / 120 * 100 - sprite['v']
            x = sprite['x'] + sprite['dx'] * dt
            return (sprite['start'] <= dt < sprite['end']
                    and x < 1920 and x + sprite['width'] > 0)

        # Each linear path has one continuous interval inside the stage.
        lo = max(1, floor((sprite['v'] + sprite['start']) * 1.2 / rate) - 2)
        hi = min(frames, ceil((sprite['v'] + sprite['end']) * 1.2 / rate) + 2)
        while lo <= hi and not visible(lo):
            lo += 1
        while lo <= hi and not visible(hi):
            hi -= 1
        if lo <= hi:
            delta[lo] += 1
            delta[hi+1] -= 1
    for i in range(1, frames + 1):
        delta[i] += delta[i-1]
    return delta[:-1]


def verify(directory, output):
    sprites = []
    for file in directory.glob('*.json'):
        group = json.loads(file.read_text())
        if group['events']:
            print('Independent interval check unavailable for scripted visibility')
            return
        sprites.extend(group['sprites'])
    for row in output.splitlines():
        if not row.startswith('rate '):
            continue
        values = row.split()
        metrics = dict(zip(values[::2], map(float, values[1::2])))
        rate = metrics['rate']
        counts = count_at_samples(sprites, int(metrics['frames']), rate)
        if sum(counts) != metrics['expected'] or max(counts) != metrics['peak']:
            raise ValueError('Mismatch in Swift visibility totals')
        for line in output.splitlines():
            if not line.startswith('event '):
                continue
            speed, _, _, real_time, eligible, _, drawn = map(float, line.split()[1:])
            if speed == rate and not (counts[round(real_time * 120)] == eligible == drawn):
                raise ValueError('Mismatch at a refresh')
        print('Verified visibility', rate, sum(counts), max(counts))
