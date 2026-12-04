"""Install the signed development build on a connected physical iPhone."""
from pathlib import Path
import json
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
app = root / "build/iPhone/Build/Products/Release-iphoneos/DeviceAI.app"
if not app.exists():
    raise SystemExit("请先运行 bash scripts/build_device.sh 生成签名安装包。")
with tempfile.TemporaryDirectory(prefix="deviceai-devices-") as temporary:
    report = Path(temporary) / "devices.json"
    subprocess.run(["xcrun", "devicectl", "list", "devices", "--json-output", str(report)],
                   check=True, stdout=subprocess.DEVNULL)
    devices = json.loads(report.read_text())["result"]["devices"]
    phones = [
        device for device in devices
        if device.get("hardwareProperties", {}).get("deviceType") == "iPhone"
        and device.get("connectionProperties", {}).get("tunnelState") not in {None, "unavailable", "disconnected"}
        and device.get("deviceProperties", {}).get("developerModeStatus") == "enabled"
    ]
    if len(sys.argv) > 1:
        phones = [device for device in phones if sys.argv[1] in {
            device["identifier"], device["deviceProperties"].get("name"),
            device["hardwareProperties"].get("udid"),
        }]
    if not phones:
        raise SystemExit("尚无可安装的 iPhone。请连接并解锁手机、信任这台 Mac，并开启手机的开发者模式。")
    if len(phones) > 1:
        for device in phones:
            print(f"{device['deviceProperties']['name']}: {device['identifier']}")
        raise SystemExit("请运行 python3 scripts/install_iphone.py <设备标识> 选择要安装的手机。")
    device = phones[0]
    subprocess.run(["xcrun", "devicectl", "device", "install", "app",
                    "--device", device["identifier"], str(app)], check=True)
    print(f"已安装「随身 AI」到 {device['deviceProperties']['name']}。请在手机主屏幕打开。")
