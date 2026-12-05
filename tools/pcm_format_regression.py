"""Guard the decoder boundary against content-dependent PCM format guessing."""
from pathlib import Path
import re
s = (Path(__file__).resolve().parents[1] / "entry/src/main/cpp/eq_pipeline.cpp").read_text(encoding="utf-8")
callback = s[s.index("cb.onNewOutputBuffer ="):s.index("OH_AudioCodec_RegisterCallback")]
# The same boundary must use the codec-declared format for silence, Nyquist tones,
# and noise alike: no sample-derived write may change the format before conversion.
assert "bitsPerSample.store" not in callback
assert "probeBits" not in s
assert re.search(r"appendAsFloat\(data,.*?c->bitsPerSample.load\(\), c->channels, chunk\)", callback, re.S)
print("PCM boundary preserves codec format independently of waveform content")
