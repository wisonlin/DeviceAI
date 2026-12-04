English G2P is adapted from Jud/kokoro-coreml commit 6bfc02afb237a311caee927482e58c028edb6acb, originally MisakiSwift (Apache-2.0). The optional neural BART fallback has been removed; existing letter-spelling fallback is retained. No model download occurs.

Mandarin pinyin normalization, number normalization, tone sandhi and Bopomofo mapping are from FluidInference/FluidAudio commit 2faffc237b7b78ae80d938c52cf91700d6709bc5 (Apache-2.0). The local runtime uses a pypinyin phrase dictionary rather than the optional neural polyphone model. Contextual polyphones and prosody can still be wrong. LocalPhonemizer is DeviceAI integration code.

The exact pypinyin data version and exported dictionary checksum are recorded in the TTS conversion manifest. Original license files are retained alongside this notice.
