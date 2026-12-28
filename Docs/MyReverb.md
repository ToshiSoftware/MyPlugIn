# MyReverb

Stereo plate reverb. Sources: `Sources/MyReverb`; tests: `Tests/MyReverbTests`.

| Parameter | Address | Range | Default |
|---|---|---|---|
| HPF | 0 | Thru (0) to 1 kHz | 80 Hz |
| LPF | 1 | 200 Hz to 24 kHz (Thru) | 8 kHz |
| RT | 2 | 0.1 to 60 s | 2 s |
| PD (pre-delay) | 3 | 0 to 1 s | 20 ms |
| MIX | 4 | 0 to 100 % wet | 100 % |
| WIDTH | 5 | 0 (mono) to 100 % | 100 % |

Faders, left to right: HPF, LPF, RT, PD, WIDTH, MIX. Tapers: HPF and LPF
logarithmic (HPF bottom and LPF top are Thru), RT logarithmic, PD square law
(middle = 250 ms), WIDTH and MIX linear. WIDTH was added later; saved states
without it load at 100 %.

## Pictures

Between the meters and the faders (editor 300 x 609).

**Decay graph** (`ReverbDecayGraph`).
Level up (0 to -60 dB), time across: the dry sound, the gap of PD, and the
tail falling 60 dB in RT. The dry sound stays at the left and PD moves the
whole reverb, its shape unchanged, on a square law (0 to 1 s over about a
quarter of the width, so 20 ms can be seen). RT is linear in seconds from the
reverb's start, on the shortest scale that holds it (0.25 to 60 s). MIX sets
the heights; at 100 % the dry sound is an outline.
Dragging sideways moves PD (left part) or RT (right part); ⌘ fine, ⌥-click
resets. It draws the settings, not the sound playing: the 40 ms rise and the
faster treble decay are left out.

**FILTER** (`ReverbFilterGraph`): the response of HPF and LPF, 20 Hz to
20 kHz, 0 to -30 dB, with a dot and the frequency at each cutoff in use. Dragging sideways
moves the nearer cutoff, which follows the pointer.

**WIDTH** (`ReverbWidthPicture`): the reverb as a fan in front of the
listener, 4 degrees to each side at 0 % and 60 at 100 %. A symbol, not a
measurement of the image. Dragging sideways moves WIDTH.

## Signal path

Pre-delay (crossfades between delay times), two all-pass diffusers per side
(gains 0.45 and 0.375), an 8-line feedback delay network with a Hadamard
matrix and an all-pass (gain 0.3) in each feedback path, so echo density
rises with every reflection; then the stereo image stage (WIDTH), then
3rd-order Butterworth HPF and LPF on the wet signal, then mix.

- **Lines**: 31 to 97 ms, irregularly spaced primes, each with its own
  absorbent filter. RT is the time to fall 60 dB in the low and middle
  range (each line's feedback gain comes from its own length); the treble
  decays in about 0.85 of that time. Long RTs are held to the loudness of a
  2 s tail. No limiting anywhere.
- **Light diffusion**: the first 100 to 200 ms stay grainy, as on a classic
  digital plate, which keeps a low reverb level audible ("presence"). Echo density
  (normalized, 1 = noise-like) at 50 / 100 / 200 ms: 0.43 / 0.66 / 0.96
  (reference 0.48 / 0.63 / 0.76; before 0.66 / 0.89 / 1.02).
- **Fixed point**: the line memories and loop all-passes hold 18-bit words,
  the absorbent and interpolation filters 22-bit products, all truncated
  toward zero, as in 1980s digital reverb hardware, which commonly
  computed in 18 bits. Loud signals are unchanged; quiet tails fade out a little sooner.
- **Denormals**: the tank's tail ends in exact zeros. The float stages after
  it (stereo image, HPF, LPF) set states below 1e-20 to zero once per
  32-sample chunk; otherwise they settle on the smallest denormal. The
  output is exact zeros about 4 s after the input stops (RT 2 s).
- **CPU**: the fixed point and flushing cost about 16 % more than the float
  version (M2: 0.39 % to 0.45 % of one core at 48 kHz).
- **Output taps**: each side also reads its lines part way along, so the
  tail peaks about 40 ms in. Each side taps only the lines its own input
  feeds, so a panned source stays on its side for the first 50 to 100 ms
  (hard left: about +30 dB, then +13 dB), then spreads evenly.
- **Stereo image**: the side signal below 200 Hz is raised x1.3, so the low
  end is slightly anti-phase between the speakers; WIDTH then scales the
  whole side signal (0 % mono, 100 % as tuned, uncorrelated). Left and right
  are equally loud. WIDTH is smoothed like MIX.

## Tuning

Tuned against impulse responses of a commercial plate reverb plug-in
(the "reference", RT 1.98 s), captured offline from its Audio Unit, comparing the envelope, L/R
correlation per octave, level difference, echo density and the response to
a panned input:

| | Reference | MyReverb |
|---|---|---|
| Tail peak | 50 ms | 40 ms |
| 40 to 60 ms vs 130 to 160 ms | +3.5 dB | +3.9 dB |
| L/R correlation 125 Hz (early / late) | -0.13 / -0.25 | -0.50 / -0.07 |
| Hard-left input, L-R at 0-20 / 20-70 ms | +28 / +9 dB | +33 / +12 dB |
| Wet level, first second | reference | same |

The wet level matches the reference's, so the two can be compared at equal
loudness.

**Presence (2026-10-13).** The reference stays audible at a low reverb level.
Measured against MyReverb at equal wet level:
- The spectrum from 125 Hz to 4 kHz matched within 1 dB.
- The differences were the sparse early tail, more treble in the tail, and
  fixed-point traits. The reference shows constant quantization
  distortion near -110 dBFS, quiet tails that fade sooner, and idle noise
  at -79 dBFS.
- No pitch modulation could be measured on the reference.
- Diffusion, treble ratio and fixed point were compared by ear through
  temporary menus. Chosen: diffusion "Sparse 2" (input x0.6, loop 0.3),
  treble 0.85, 18 bit.

## Tried and dropped

- **Diffusion** (input diffuser scale, loop all-pass gain): 1 / 0.5 (the
  former tuning, dense within 100 ms), 0.6 / 0.5, 0.3 / 0.15 (sparser than
  the reference). Treble ratio 0.7 (the former, darker) and 1.0.

- **Separate early reflections** (left-only and right-only taps, then a
  crossed inverted copy 33 to 37 ms later): the reference has no separable
  early reflections; its first 100 ms is the start of the tail.
- **Left bias** (2 dB, after the reference's louder left side in its first
  100 ms): as a fixed gain it kept long tails on the left.
- **WIDTH above 100 %**, by more side signal or by an inverted 0.8 ms
  cross-feed (binaural): no audible gain.
- **Line length sets**, compared by ear through a PLATE menu (address 6 in
  test builds only). Measured on the 80 to 800 ms tail at RT 2 s ("repeat":
  largest autocorrelation of the envelope ripple):

  | Lines | Repeat | Notes |
  |---|---|---|
  | 34 to 85 ms | 0.16 every 80 ms | the original; heard as repeats |
  | **31 to 97 ms, irregular** | **0.12** | **chosen** |
  | 25 to 135 ms, golden ratio | 0.12 | |
  | 45 to 130 ms, geometric | 0.14 | grainier start |
  | 66 to 150 ms, Dattorro ratios | 0.22 at 10 ms | grain closest to the reference |

When comparing with another plug-in on the same channel, note that some
plug-ins change the channel layout when bypassed (one reverb we tried plays its left
input on both sides), which makes everything before it mono. MyDAW now
switches plug-ins off without their bypass.
