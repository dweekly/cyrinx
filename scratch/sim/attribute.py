"""Decode one simulated frame every way that helps say why it failed.

The stage is found by changing one thing and decoding again, not by reading a threshold:

  none        every block arrived
  timing      the same capture decodes whole when the frame's start is set to one of its arrivals
  movement    no arrival's timing rescues it, but the same paths held still decode as shipped
  movement and timing   held still it decodes only when the start is set to an arrival as well
  channel     it fails even held still: echoes, noise, or a guard that is too short
  streaming   the batch decoder has the whole frame and the streaming receiver does not
"""
from channel import arrivals, render
from core import CHIRP_TO_TRAINING, STRONGEST, core

RULES = {"strongest": STRONGEST, "0.50": 0.5, "0.35": 0.35, "0.25": 0.25, "0.15": 0.15}


def best_timing(profile, x, payload, channel):
    """The best decode with each path's own arrival, as it stands at the training symbols, taken as
    the frame's start. Not an upper bound: other starts can do better still."""
    return max((core().batch(profile, x, payload, force=a) for a in arrivals(channel, CHIRP_TO_TRAINING)),
               key=lambda d: (d.ok, -d.evm))


def two_candidate(strongest, early):
    """Astra's proposed rule: demodulate at both timings and keep the better. It sees only what a
    receiver can: CRC-valid blocks, then EVM."""
    return max((strongest, early), key=lambda d: (d.crc, -d.evm))


def stage(profile, channel, seed, x=None, shipped=None):
    wave, payload = core().encode(profile, seed)
    x = render(wave, channel) if x is None else x
    shipped = shipped or core().batch(profile, x, payload)
    if shipped.full:
        return "none" if core().stream(profile, x, payload).full else "streaming"
    if best_timing(profile, x, payload, channel).full:
        return "timing"
    still = channel.still()
    if still != channel:
        x = render(wave, still)
        if core().batch(profile, x, payload).full:
            return "movement"
        if best_timing(profile, x, payload, still).full:
            return "movement and timing"
    return "channel"
