#!/usr/bin/env python3
"""seed-show.py <Application Support/VJDeck dir> <deck 1 media file>

Writes the show the screenshots are of: the effect chains and presets, the cue list and the
two Dashboard profiles. Prints two values for defaults, as hex: the layer stack
(`masterOutputLayerStack`) and the second profile's controller mappings (`DashboardMappings_206`).

The files mirror FXChainStore, FXPreset.File, CueListLibrary and DashboardStore. A record the app
cannot read is left out without an error, so look at the pictures after changing one here.
"""
import json
import sys
import uuid
from pathlib import Path

support, media = Path(sys.argv[1]), sys.argv[2]
support.mkdir(parents=True, exist_ok=True)


def uid(name):
    return str(uuid.uuid5(uuid.NAMESPACE_URL, 'vjdeck-site/' + name)).upper()


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, ensure_ascii=False, indent=1))


# ---------------------------------------------------------------- effects

def effect(scope, kind, on=True, mix=1.0, blend=0, auto=None, **parameters):
    record = {'id': uid(f'fx/{scope}/{kind}'), 'kindID': kind, 'enabled': on, 'mix': mix, 'blendMode': blend,
              'parameters': {k: value(v) for k, v in parameters.items()}}
    if auto:
        record['automation'] = {path: {'on': True, 'shape': shape, 'every': every, 'depth': depth}
                                for path, (shape, every, depth) in auto.items()}
    return record


def value(v):
    if isinstance(v, bool):
        return {'toggle': {'_0': v}}
    if isinstance(v, str):
        return {'text': {'_0': v}}
    if isinstance(v, tuple):
        return {('point' if len(v) == 2 else 'color'): {'_0': list(v)}}
    return {'slider': {'_0': v}}


def chain(*effects):
    return {'formatVersion': 1, 'effects': list(effects)}


chains = {
    'deck1': chain(effect('deck1', 'color-adjust', saturation=1.25, contrast=1.1)),
    'deck2': chain(),
    'mini1': chain(effect('mini1', 'title', text='LIVE', size=0.1, center=(0.16, 0.84), glow=0.3)),
    'mini2': chain(effect('mini2', 'clock', size=0.05, center=(0.86, 0.1), seconds=True, glow=0.2)),
    # Kaleidoscope waits, off, for the Effects picture.
    'master': chain(effect('master', 'kaleidoscope', on=False, segments=8.0, angle=20.0,
                           auto={'angle': ('wave', 16, 0.25)}),
                    effect('master', 'glow', threshold=0.75, intensity=0.5, radius=0.02,
                           auto={'intensity': ('pulse', 1, 0.2)}),
                    effect('master', 'rgb-shift', distance=0.004, auto={'distance': ('pulse', 2, 0.15)}),
                    effect('master', 'strobe', on=False)),
}
write(support / 'effect-chains.json', {'formatVersion': 1, 'chains': chains, 'presets': {}})

presets = {
    'Neon': chain(effect('neon', 'glow', intensity=2.0), effect('neon', 'rgb-shift', distance=0.01),
                  effect('neon', 'strobe', on=False)),
    'Drop': chain(effect('drop', 'kaleidoscope', segments=8.0), effect('drop', 'strobe')),
}
for name, preset in presets.items():
    write(support / 'Effect Presets' / f'{uid("preset/" + name)}.json',
          {'formatVersion': 1, 'id': uid('preset/' + name), 'name': name, 'chain': preset})

# ---------------------------------------------------------------- cue list

film = {'bookmark': '', 'name': Path(media).name, 'path': media}


def cue(time, name, target, action, **rest):
    minutes, seconds = time.split(':')
    return {'id': uid('cue/' + time + name + target), 'enabled': True, 'time': int(minutes) * 60 + float(seconds),
            'name': name, 'target': target, 'action': action, **rest}


cues = [
    cue('00:00', 'Opening', 'deck1', 'play', file=film),
    cue('00:08', 'Title in', 'layer/mini1', 'show'),
    cue('00:16', 'Shader in', 'layer/deck2', 'show'),
    cue('00:20', 'Neon look', 'effects/master', 'preset', preset={'id': uid('preset/Neon'), 'name': 'Neon'}),
    cue('00:32', 'Drop', 'effects/master', 'on', effect={'kind': 'strobe', 'number': 1}),
    cue('00:36', 'Drop ends', 'effects/master', 'off', effect={'kind': 'strobe', 'number': 1}),
    cue('01:12', 'Chorus', 'deck1', 'hotCue', hotCue=3),
    cue('02:40', 'Blackout', 'master', 'off'),
]
write(support / 'cue-lists.json', {'selected': uid('list'), 'lists': [
    {'formatVersion': 1, 'id': uid('list'), 'name': 'Friday Night', 'source': 'generated',
     'dayStart': 21600, 'loadAhead': 10, 'cues': cues}]})

# ---------------------------------------------------------------- Dashboard

MASTER = 5  # MIDIMappingStore.masterDeck


def fx(scope, kind, control, low, high):
    return {'effect': {'scope': scope, 'kind': kind, 'number': 1, 'control': control}, 'from': low, 'to': high}


def app(surface, action):
    return {'app': {'surface': surface, 'action': action}, 'from': 0, 'to': 1}


def control(kind, x, y, *links, name, height=1, mode='toggle', at=0.5, board='live'):
    record = {'id': uid(f'dash/{board}/{x}/{y}'), 'kind': kind, 'name': name, 'x': x, 'y': y,
              'width': 1, 'height': height, 'links': list(links)}
    if kind == 'button':
        record['mode'] = mode
    else:
        record['value'] = at
    return record


live = [
    control('knob', 0, 0, fx('master', 'glow', 'intensity', 0, 5), name='Glow'),
    control('knob', 1, 0, fx('master', 'glow', 'radius', 0.002, 0.1), name='Radius'),
    control('knob', 2, 0, fx('master', 'rgb-shift', 'distance', 0, 0.05), name='RGB'),
    control('knob', 3, 0, fx('master', 'kaleidoscope', 'angle', -180, 180), name='Angle'),
    control('knob', 4, 0, fx('deck1', 'color-adjust', 'saturation', 0, 2), name='Color'),
    control('knob', 5, 0, fx('deck1', 'color-adjust', 'contrast', 0, 2), name='Contrast'),
    control('knob', 6, 0, app(1, 'Rate Fader'), name='Rate 1'),
    control('knob', 7, 0, app(MASTER, 'Opacity'), name='Master'),
    control('fader', 0, 1, app(1, 'Volume'), name='Vol 1', height=3),
    control('fader', 1, 1, app(2, 'Volume'), name='Vol 2', height=3),
    control('fader', 2, 1, app(101, 'Layer Opacity'), name='Title', height=3),
    control('fader', 3, 1, app(MASTER, 'Crossfade'), name='A / B', height=3),
    control('button', 4, 1, app(1, 'Play/Pause'), name='Play 1'),
    control('button', 5, 1, app(1, 'Loop'), name='Loop 1'),
    control('button', 6, 1, app(101, 'Layer Show/Hide'), name='Title'),
    control('button', 7, 1, app(102, 'Layer Show/Hide'), name='Clock'),
    *(control('button', 3 + n, 2, app(1, f'Hot Cue {n}'), name=f'Cue {n}') for n in range(1, 5)),
    control('button', 4, 3, fx('master', 'glow', 'on', 0, 1), name='Glow'),
    control('button', 5, 3, fx('master', 'rgb-shift', 'on', 0, 1), name='RGB'),
    control('button', 6, 3, fx('master', 'kaleidoscope', 'on', 0, 1), name='Kaleido'),
    control('button', 7, 3, fx('master', 'strobe', 'on', 0, 1), name='Strobe', mode='hold'),
]

# The profile shown in mapping mode: every control has an input of a small controller or a phone.
def row(kind, y, *links, **size):
    return [control(kind, x, y, link, name=name, board='mixer', **size) for x, (name, link) in enumerate(links)]


mixer = [
    *row('knob', 0, ('Rate 1', app(1, 'Rate Fader')), ('Color', fx('deck1', 'color-adjust', 'saturation', 0, 2)),
         ('Contrast', fx('deck1', 'color-adjust', 'contrast', 0, 2)),
         ('Angle', fx('master', 'kaleidoscope', 'angle', -180, 180)), ('Rate 2', app(2, 'Rate Fader')),
         ('Glow', fx('master', 'glow', 'intensity', 0, 5)), ('Radius', fx('master', 'glow', 'radius', 0.002, 0.1)),
         ('RGB', fx('master', 'rgb-shift', 'distance', 0, 0.05))),
    *row('button', 1, *((f'Cue {n}', app(1, f'Hot Cue {n}')) for n in range(1, 9))),
    *row('fader', 2, ('Vol 1', app(1, 'Volume')), ('Vol 2', app(2, 'Volume')), ('A / B', app(MASTER, 'Crossfade')),
         ('Master', app(MASTER, 'Opacity')), ('Title', app(101, 'Layer Opacity')), ('Clock', app(102, 'Layer Opacity')),
         ('Rate M1', app(101, 'Rate Fader')), ('Rate M2', app(102, 'Rate Fader')), height=2),
]


def mapping(control, number):
    record = {'dashboard': {'id': control['id'], 'button': control['kind'] == 'button'}, 'channel': 0,
              'noteOrCC': number, 'isCC': control['kind'] != 'button', 'inputKind': 'midi',
              'deviceID': 0, 'deviceName': 'All', 'relativeDirection': 1}
    if control['kind'] == 'fader' and control['x'] >= 4:
        record |= {'inputKind': 'osc', 'noteOrCC': 0, 'isCC': False, 'deviceName': 'OSC',
                   'oscAddress': f"/fader/{control['x'] - 3}"}
    return record


first = {'knob': 21, 'button': 36, 'fader': 41}
mappings = [mapping(c, first[c['kind']] + c['x']) for c in mixer]

write(support / 'dashboard.json', {'formatVersion': 2, 'nextID': 207, 'profiles': [
    {'id': 205, 'name': 'Live', 'isOn': True, 'controls': live},
    {'id': 206, 'name': 'Mixer', 'isOn': True, 'controls': mixer}]})

# ---------------------------------------------------------------- layers


def style(blend=0, opacity=1.0):
    return {'enabled': True, 'opacity': opacity, 'blendMode': blend, 'alphaMode': 0}


def deck_layer(name, number, *look):
    return {'regular': {'_0': {'id': uid('layer/' + name), 'name': name, 'source': {'deck': {'_0': number}},
                               **style(*look)}}}


stack = {'schemaVersion': 1, 'isEnabled': True, 'nodes': [
    {'group': {'_0': {'id': uid('layer/titles'), 'name': 'Titles', 'isExpanded': True, **style(),
                      'children': [deck_layer('Mini 1', 101), deck_layer('Mini 2', 102)]}}},
    deck_layer('Deck 2', 2, 2, 0.4),  # Screen
    {'abMixer': {'_0': {'id': uid('layer/ab'), **style()}}},
]}
print(json.dumps(stack).encode().hex(), json.dumps(mappings).encode().hex())
