#!/usr/bin/env bash
# ตัวติดตั้ง ThunderZ-Macro (Manjaro / Arch + KDE Plasma)
set -e
[ "$EUID" -eq 0 ] && { echo "อย่ารันด้วย sudo ให้รัน: bash ThunderZ-Macro-Install.sh"; exit 1; }
command -v pacman >/dev/null || { echo "รองรับเฉพาะ Manjaro / Arch"; exit 1; }

echo "== ติดตั้งส่วนประกอบ =="
sudo pacman -S --needed --noconfirm python python-evdev python-pyqt6
if ! command -v kdotool >/dev/null; then
  sudo pacman -S --needed --noconfirm kdotool || {
    if command -v pamac >/dev/null; then pamac build --no-confirm kdotool
    elif command -v yay >/dev/null; then yay -S --noconfirm kdotool
    else paru -S --noconfirm kdotool; fi; }
fi

echo "== ตั้งสิทธิ์ใช้เมาส์ =="
sudo tee /etc/udev/rules.d/70-thunderz-macro.rules >/dev/null <<'R'
KERNEL=="uinput", SUBSYSTEM=="misc", TAG+="uaccess", OPTIONS+="static_node=uinput"
SUBSYSTEM=="input", ENV{ID_INPUT_MOUSE}=="1", TAG+="uaccess"
R
echo uinput | sudo tee /etc/modules-load.d/uinput.conf >/dev/null
sudo modprobe uinput
sudo udevadm control --reload
sudo udevadm trigger --subsystem-match=input --subsystem-match=misc

echo "== ติดตั้งโปรแกรม =="
dir="$HOME/.local/share/thunderz-macro"
mkdir -p "$dir"
cat > "$dir/thunderz_macro.py" <<'ZEOF'
#!/usr/bin/env python3
"""ThunderZ-Macro: ปรับปุ่มเมาส์แยกตามแอป สำหรับ Linux (evdev + uinput)"""
import json, os, shutil, subprocess, sys, threading, time
from pathlib import Path
from select import select

from evdev import InputDevice, UInput, ecodes as e, list_devices
from PyQt6.QtCore import QTimer
from PyQt6.QtWidgets import *

CONFIG = Path.home() / ".config/thunderz-macro.json"
BUTTONS = {"left": "คลิกซ้าย", "right": "คลิกขวา", "middle": "ปุ่มกลาง", "side": "ปุ่มข้าง 1 (หลัง)",
           "extra": "ปุ่มข้าง 2 (หน้า)", "wheel_up": "ลูกกลิ้งขึ้น", "wheel_down": "ลูกกลิ้งลง",
           "back": "ปุ่มข้าง 3", "forward": "ปุ่มข้าง 4", "task": "ปุ่มเสริม",
           "tilt_left": "เอียงลูกกลิ้งซ้าย", "tilt_right": "เอียงลูกกลิ้งขวา"}
CODES = {"left": e.BTN_LEFT, "right": e.BTN_RIGHT, "middle": e.BTN_MIDDLE,
         "side": e.BTN_SIDE, "extra": e.BTN_EXTRA, "back": e.BTN_BACK,
         "forward": e.BTN_FORWARD, "task": e.BTN_TASK}
ACTIONS = {"default": "ปกติ", "off": "ปิดปุ่ม", "keys": "กดคีย์ (ctrl+c)",
           "mouse": "ปุ่มเมาส์ (left)", "hold": "รัวคลิกตอนกดค้าง",
           "toggle": "รัวคลิกเปิด/ปิด", "macro": "มาโคร"}
ALIAS = {"ctrl": "leftctrl", "shift": "leftshift", "alt": "leftalt", "win": "leftmeta",
         "lmb": "left", "rmb": "right", "mmb": "middle"}


def key_code(name):
    name = name.strip().lower().strip("{}")  # รับแบบ XMBC ได้ เช่น {LMB}
    name = ALIAS.get(name, name)
    if name in CODES:
        return CODES[name]
    return e.ecodes["KEY_" + name.upper()]


def parse(kind, value):
    """แปลงข้อความเป็นคำสั่ง ถ้าพิมพ์ผิดจะเกิด error"""
    if kind in ("keys", "mouse"):
        return [key_code(k) for k in value.split("+")]
    if kind == "macro":
        steps = []
        for part in value.split(","):
            part = part.strip().lower()
            if part.startswith("wait "):
                steps.append(float(part[5:]) / 1000)
            else:
                steps.append([key_code(k) for k in part.split("+")])
        return steps
    if kind in ("hold", "toggle"):
        return key_code(value or "left")


class Engine(threading.Thread):
    def __init__(self, path, profiles, cps):
        super().__init__(daemon=True)
        self.dev = InputDevice(path)
        self.profiles, self.cps = profiles, cps
        self.app, self.running = "", True
        self.last = "-"  # ปุ่มล่าสุดที่อ่านได้ ไว้ตรวจปัญหา
        self.mouse = UInput.from_device(self.dev, name="ThunderZ virtual mouse")
        keys = [c for n, c in e.ecodes.items() if n.startswith("KEY_") and c < 248]
        self.kbd = UInput({e.EV_KEY: keys + list(CODES.values())},
                          name="ThunderZ virtual keys")
        self.held, self.clickers = {}, {}

    def send(self, code, value):
        # ปุ่มเมาส์ต้องส่งผ่านเมาส์เสมือน ถ้าส่งผ่านคีย์บอร์ด libinput จะทิ้ง
        out = self.mouse if code in CODES.values() else self.kbd
        out.write(e.EV_KEY, code, value)
        out.syn()

    def tap(self, codes):
        for c in codes:
            self.send(c, 1)
        time.sleep(0.012)
        for c in reversed(codes):
            self.send(c, 0)

    def click_loop(self, code, cps, stop):
        period = 1 / cps
        next_time = time.perf_counter()
        while not stop.is_set():
            self.send(code, 1)
            stop.wait(period / 2)
            self.send(code, 0)
            next_time = max(next_time + period, time.perf_counter())
            stop.wait(next_time - time.perf_counter())

    def start_click(self, button, code):
        profile = self.profiles.get(self.app) or self.profiles.get("*", {})
        row = profile.get(button, [])
        cps = row[2] if len(row) > 2 else profile.get("_cps", self.cps)
        stop = threading.Event()
        thread = threading.Thread(target=self.click_loop, args=(code, cps, stop), daemon=True)
        self.clickers[button] = (stop, thread)
        thread.start()

    def stop_click(self, button):
        if button in self.clickers:
            stop, thread = self.clickers.pop(button)
            stop.set()
            thread.join(1)

    def run_macro(self, steps):
        for step in steps:
            if isinstance(step, float):
                time.sleep(step)
            else:
                self.tap(step)

    def mapping(self, button):
        profile = self.profiles.get(self.app) or self.profiles.get("*", {})
        kind, value = profile.get(button, ("default", ""))[:2]
        if kind in ("hold", "toggle") and not value and button in ("left", "right", "middle"):
            value = button  # เว้นว่าง = รัวปุ่มเดียวกับแถวนั้น
        return kind, parse(kind, value)

    def handle(self, button, value):
        """คืน True ถ้าโปรแกรมจัดการเอง (ไม่ส่งปุ่มเดิมต่อ)"""
        if value == 2:
            return button in self.held
        if value == 1:
            kind, data = self.mapping(button)
            if kind == "default":
                return False
            self.held[button] = (kind, data)
            if kind in ("keys", "mouse"):
                for c in data:
                    self.send(c, 1)
            elif kind == "hold":
                self.start_click(button, data)
            elif kind == "toggle":
                if button in self.clickers:
                    self.stop_click(button)
                else:
                    self.start_click(button, data)
            elif kind == "macro":
                threading.Thread(target=self.run_macro, args=(data,), daemon=True).start()
            return True
        if button not in self.held:
            return False
        kind, data = self.held.pop(button)
        if kind in ("keys", "mouse"):
            for c in reversed(data):
                self.send(c, 0)
        elif kind == "hold":
            self.stop_click(button)
        return True

    def set_app(self, app):
        if app != self.app:
            self.app = app
            for button in list(self.clickers):
                self.stop_click(button)  # สลับหน้าต่างแล้วหยุดรัวทันที

    def run(self):
        names = {code: name for name, code in CODES.items() if name in BUTTONS}
        try:
            self.dev.grab()
            while self.running:
                if not select([self.dev.fd], [], [], 0.2)[0]:
                    continue
                for ev in self.dev.read():
                    if ev.type == e.EV_KEY and ev.code in names:
                        if ev.value == 1:
                            self.last = names[ev.code]
                        if self.handle(names[ev.code], ev.value):
                            continue
                    elif ev.type == e.EV_REL and ev.code in (e.REL_WHEEL, e.REL_HWHEEL, 11, 12):  # 11, 12 = hi-res
                        if ev.code in (e.REL_WHEEL, 11):
                            button = "wheel_up" if ev.value > 0 else "wheel_down"
                        else:
                            button = "tilt_right" if ev.value > 0 else "tilt_left"
                        if self.mapping(button)[0] != "default":
                            if ev.code in (e.REL_WHEEL, e.REL_HWHEEL):
                                self.handle(button, 1)
                                self.handle(button, 0)
                            continue
                    self.mouse.write_event(ev)
        except OSError as err:
            print("อุปกรณ์หลุด:", err)
        finally:
            for button in list(self.clickers):
                self.stop_click(button)
            self.mouse.close()
            self.kbd.close()
            self.dev.close()


def active_app():
    try:
        return subprocess.run(["kdotool", "getactivewindow", "getwindowclassname"],
                              capture_output=True, text=True, timeout=1).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ""


def kdo(*args):
    try:
        return subprocess.run(["kdotool", *args], capture_output=True,
                              text=True, timeout=2).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ""


def open_windows():
    """คืนรายการ {class: ชื่อหน้าต่าง} ของโปรแกรมที่เปิดอยู่"""
    found = {}
    for wid in kdo("search", "--name", ".").splitlines():
        app, title = kdo("getwindowclassname", wid), kdo("getwindowname", wid)
        if app and title and app != "plasmashell" and not title.startswith("ThunderZ"):
            found[app] = title
    return found


class Window(QWidget):
    def __init__(self):
        super().__init__()
        self.setWindowTitle("ThunderZ-Macro")
        self.engine = None
        self.loading = True  # กันบันทึกระหว่างโหลดค่าลงช่อง
        try:
            self.cfg = json.loads(CONFIG.read_text())
        except (OSError, ValueError):
            self.cfg = {"cps": 10, "profiles": {"*": {}}}
        layout = QVBoxLayout(self)
        form = QFormLayout()
        layout.addLayout(form)

        self.device = QComboBox()
        for path in list_devices():
            d = InputDevice(path)
            caps = d.capabilities()
            if e.BTN_LEFT in caps.get(e.EV_KEY, []) and e.REL_X in caps.get(e.EV_REL, []):
                self.device.addItem(d.name, path)
            d.close()
        form.addRow("เมาส์", self.device)
        profiles = self.cfg["profiles"]
        if all(v[0] == "default" for k, v in profiles.get("*", {}).items() if k != "_cps"):
            profiles.pop("*", None)
        self.current = ""
        self.tabs = QTabBar()
        self.tabs.setExpanding(False)
        for name in profiles:
            self.tabs.addTab("ทุกแอป" if name == "*" else profiles[name].get("_name", name))
            self.tabs.setTabData(self.tabs.count() - 1, name)
        form.addRow("เกม", self.tabs)
        self.games = QComboBox()
        self.games.setMinimumWidth(260)
        refresh = QPushButton("รีเฟรช")
        refresh.clicked.connect(self.refresh_games)
        pick = QHBoxLayout()
        pick.addWidget(self.games, 1)
        pick.addWidget(refresh)
        form.addRow("เลือกเกม", pick)
        self.refresh_games()
        add = QPushButton("+ เพิ่มเกมที่เลือก")
        add.clicked.connect(self.add_app)
        grab = QPushButton("จับเกมที่เปิดอยู่ (กดแล้วคลิกเข้าเกมใน 5 วินาที)")
        grab.clicked.connect(self.grab_game)
        form.addRow(grab)
        remove = QPushButton("ลบหน้านี้")
        remove.clicked.connect(self.remove_page)
        row = QHBoxLayout()
        row.addWidget(add)
        row.addWidget(remove)
        form.addRow(row)

        self.rows = {}
        for key, label in BUTTONS.items():
            kind, value = QComboBox(), QLineEdit()
            for k, text in ACTIONS.items():
                kind.addItem(text, k)
            cps = QSpinBox()
            cps.setRange(1, 50)
            cps.setSuffix(" CPS")
            row = QHBoxLayout()
            row.addWidget(kind)
            row.addWidget(value)
            row.addWidget(cps)
            form.addRow(label, row)
            self.rows[key] = (kind, value, cps)
            kind.currentIndexChanged.connect(self.autosave)
            value.editingFinished.connect(self.autosave)
            cps.valueChanged.connect(self.autosave)

        save = QPushButton("บันทึก")
        save.clicked.connect(self.save)
        self.toggle = QPushButton("เริ่มทำงาน")
        self.toggle.clicked.connect(self.start_stop)
        layout.addWidget(save)
        layout.addWidget(self.toggle)
        self.status = QLabel("หยุดอยู่")
        layout.addWidget(self.status)

        self.tabs.currentChanged.connect(self.switch_page)
        self.switch_page()
        self.timer = QTimer(self)
        self.timer.timeout.connect(self.poll)
        self.timer.start(500)

    def switch_page(self, _=None):
        old = self.current
        if old in self.cfg["profiles"]:
            self.save()  # เก็บหน้าเดิมก่อนเปลี่ยน
        self.current = self.tabs.tabData(self.tabs.currentIndex()) or ""
        data = self.cfg["profiles"].get(self.current, {})
        self.loading = True
        for key, (kind, value, cps) in self.rows.items():
            row = data.get(key, ["default", ""])
            k, v = row[:2]
            cps.setValue(row[2] if len(row) > 2 else data.get("_cps", self.cfg["cps"]))
            cps.setEnabled(bool(self.current))
            kind.setCurrentIndex(kind.findData(k))
            value.setText(v)
            kind.setEnabled(bool(self.current))
            value.setEnabled(bool(self.current))

        self.loading = False

    def autosave(self, *_):
        if not self.loading and self.save(quiet=True):
            self.status.setText("บันทึกแล้ว")

    def refresh_games(self):
        self.games.clear()
        for app, title in open_windows().items():
            self.games.addItem(title, app)

    def grab_game(self):
        if not shutil.which("kdotool"):
            return QMessageBox.warning(self, "ไม่พบ kdotool", "ติดตั้งก่อน: yay -S kdotool")
        self.status.setText("คลิกเข้าหน้าต่างเกมเลย...")
        QTimer.singleShot(5000, self.finish_grab)

    def finish_grab(self):
        app = active_app()
        title = kdo("getactivewindow", "getwindowname")
        if not app or title.startswith("ThunderZ"):
            return self.status.setText("จับไม่ได้ ต้องคลิกเข้าหน้าต่างเกมก่อนครบเวลา")
        self.games.clear()
        self.games.addItem(title or app, app)
        self.add_app()

    def add_app(self):
        app, title = self.games.currentData(), self.games.currentText()
        if not app:
            return self.status.setText("ไม่พบเกม เปิดเกมก่อนแล้วกดรีเฟรช")
        if app not in self.cfg["profiles"]:
            self.cfg["profiles"][app] = {"_name": title}
            index = self.tabs.addTab(title)
            self.tabs.setTabData(index, app)
        for i in range(self.tabs.count()):
            if self.tabs.tabData(i) == app:
                self.tabs.setCurrentIndex(i)
        self.switch_page()

    def remove_page(self):
        if not self.current:
            return
        self.cfg["profiles"].pop(self.current, None)
        self.current = ""
        self.tabs.removeTab(self.tabs.currentIndex())
        self.switch_page()
        self.write_config()

    def write_config(self):
        CONFIG.parent.mkdir(parents=True, exist_ok=True)
        CONFIG.write_text(json.dumps(self.cfg, indent=2, ensure_ascii=False))

    def save(self, quiet=False):
        if not self.current:
            return True
        data = {}
        for key, (kind, value, cps) in self.rows.items():
            k, v = kind.currentData(), value.text()
            try:
                parse(k, v)
            except (KeyError, ValueError):
                if quiet:
                    self.status.setText(f"ยังไม่บันทึก ค่าไม่ถูกต้อง: {BUTTONS[key]}")
                    return False
                QMessageBox.warning(self, "ค่าไม่ถูกต้อง", f"{BUTTONS[key]}: {v}")
                return False
            data[key] = [k, v, cps.value()]
        old = self.cfg["profiles"].get(self.current, {})
        if "_name" in old:
            data["_name"] = old["_name"]
        self.cfg["profiles"][self.current] = data
        self.write_config()
        return True

    def start_stop(self):
        if self.engine:
            self.stop()
        elif self.device.currentData() and self.save():
            try:
                self.engine = Engine(self.device.currentData(),
                                     self.cfg["profiles"], self.cfg["cps"])
                self.engine.start()
                self.toggle.setText("หยุด")
            except OSError as err:
                QMessageBox.critical(self, "เปิดอุปกรณ์ไม่ได้", str(err))

    def stop(self):
        if self.engine:
            self.engine.running = False
            self.engine.join(2)
            self.engine = None
        self.toggle.setText("เริ่มทำงาน")
        self.status.setText("หยุดอยู่")

    def poll(self):
        if not self.engine:
            return
        if not self.engine.is_alive():
            return self.stop()
        app = active_app()
        self.engine.set_app(app)
        self.status.setText(f"ทำงานอยู่ | หน้าต่าง: {app or '-'} | ปุ่มล่าสุด: {self.engine.last}")

    def closeEvent(self, event):
        self.stop()
        event.accept()


def install_launcher():
    path = Path.home() / ".local/share/applications/thunderz-macro.desktop"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("[Desktop Entry]\nType=Application\nName=ThunderZ-Macro\n"
                    f'Exec=/usr/bin/python3 "{os.path.abspath(__file__)}"\n'
                    "Icon=input-mouse\nCategories=Utility;\n")
    print("สร้างไอคอนในเมนูแล้ว:", path)


if __name__ == "__main__":
    if "--install" in sys.argv:
        install_launcher()
    else:
        app = QApplication(sys.argv)
        window = Window()
        window.show()
        sys.exit(app.exec())
ZEOF
/usr/bin/python3 "$dir/thunderz_macro.py" --install
echo "เสร็จแล้ว เปิด ThunderZ-Macro จากเมนูโปรแกรมได้เลย"
