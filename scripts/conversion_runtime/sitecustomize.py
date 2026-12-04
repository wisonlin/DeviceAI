"""Avoid hardware specialization of intermediate Qwen conversion artifacts.

Only active in the dedicated conversion subprocess. Final models are loaded and
tested through the native Swift runtime; conversion math remains unchanged.
"""
import os
if os.environ.get("DEVICEAI_CONVERSION_ONLY") == "1":
    import coremltools as ct
    original_convert = ct.convert
    original_init = ct.models.MLModel.__init__
    def convert(*args, **kwargs):
        kwargs["skip_model_load"] = True
        return original_convert(*args, **kwargs)
    def initialize(self, *args, **kwargs):
        kwargs.setdefault("skip_model_load", True)
        return original_init(self, *args, **kwargs)
    ct.convert = convert
    ct.models.MLModel.__init__ = initialize
