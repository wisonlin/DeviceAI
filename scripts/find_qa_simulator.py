"""Print the device ID for the project's dedicated iOS simulator."""

import json
import subprocess


devices_by_runtime = json.loads(
    subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "--json"])
)["devices"]
matches = [
    device["udid"]
    for runtime, devices in devices_by_runtime.items()
    if ".iOS-" in runtime
    for device in devices
    if device["name"] == "DeviceAI Background QA"
]
if len(matches) != 1:
    raise SystemExit("Set DEVICEAI_SIMULATOR_ID to the UUID of an available iOS simulator.")
print(matches[0])
