"""Windows 上的「Remo 手机麦克风」。

用 VB-Audio 的免费虚拟声卡 VB-CABLE：往播放端（CABLE Input）写进去的声音，从录音端（CABLE Output）就能录到。
install.ps1 装好后把它们改名成「Remo 手机麦克风通道（内部）」和「Remo 手机麦克风」（见 setup_devices）。

从手机按住说话时（PhoneMic）：
1. 系统默认录音设备临时切到「Remo 手机麦克风」，原来的记在 mic_state.json 里；
   松手 2 秒后换回去，Remo 中途退出或崩溃，下次启动也会换回去。在电脑上直接说话不受影响。
2. 手机传来的声音（24 kHz、16 位、单声道）攒够 60 毫秒再开始往「通道」里放，网络抖一下也不会断音。

所有 COM 调用都在 PhoneMic 自己的线程上做（MTA）。
"""

from __future__ import annotations

import concurrent.futures
import ctypes
import json
import logging
import os
import re
import threading
import time
from ctypes import POINTER, Structure, byref, c_int, c_ushort, c_void_p, wintypes

import comtypes
from comtypes import CLSCTX_ALL, COMMETHOD, GUID, HRESULT, IUnknown

log = logging.getLogger("remo.mic")

MIC_RATE = 24_000          # 手机上传的采样率（Remo.micSampleRate）
PRIME_SECONDS = 0.06       # 抖动缓冲
CABLE_INTERFACE = "VB-Audio Virtual Cable"
RECORD_NAME = "Remo 手机麦克风"
WRITE_NAME = "Remo 手机麦克风通道（内部）"

E_RENDER, E_CAPTURE = 0, 1
ROLES = (0, 1, 2)          # eConsole、eMultimedia、eCommunications
DEVICE_STATE_ACTIVE = 1
STGM_READ, STGM_READWRITE = 0, 2
VT_LPWSTR = 31


# ---------------------------------------------------------------- COM 接口（Core Audio）

class PROPERTYKEY(Structure):
    _fields_ = [("fmtid", GUID), ("pid", wintypes.DWORD)]


class PROPVARIANT(Structure):
    # 64 位下 24 字节：vt + 3 个保留字 + 16 字节的联合体
    _fields_ = [("vt", c_ushort), ("r1", c_ushort), ("r2", c_ushort), ("r3", c_ushort),
                ("p", c_void_p), ("p2", c_void_p)]


def _pkey(fmtid: str, pid: int) -> PROPERTYKEY:
    return PROPERTYKEY(GUID(fmtid), pid)


PKEY_DEVICE_DESC = _pkey("{a45c254e-df1c-4efd-8020-67d146a850e0}", 2)
PKEY_FRIENDLY_NAME = _pkey("{a45c254e-df1c-4efd-8020-67d146a850e0}", 14)
PKEY_INTERFACE_NAME = _pkey("{026e516e-b814-414b-83cd-856d6fef4822}", 2)


class IPropertyStore(IUnknown):
    _iid_ = GUID("{886d8eeb-8cf2-4446-8d02-cdba1dbdcf99}")
    _methods_ = [
        COMMETHOD([], HRESULT, "GetCount", (["out"], POINTER(wintypes.DWORD), "count")),
        COMMETHOD([], HRESULT, "GetAt", (["in"], wintypes.DWORD, "i"), (["out"], POINTER(PROPERTYKEY), "key")),
        COMMETHOD([], HRESULT, "GetValue", (["in"], POINTER(PROPERTYKEY), "key"), (["in"], POINTER(PROPVARIANT), "pv")),
        COMMETHOD([], HRESULT, "SetValue", (["in"], POINTER(PROPERTYKEY), "key"), (["in"], POINTER(PROPVARIANT), "pv")),
        COMMETHOD([], HRESULT, "Commit"),
    ]


class IMMDevice(IUnknown):
    _iid_ = GUID("{D666063F-1587-4E43-81F1-B948E807363F}")
    _methods_ = [
        COMMETHOD([], HRESULT, "Activate", (["in"], POINTER(GUID), "iid"), (["in"], wintypes.DWORD, "ctx"),
                  (["in"], c_void_p, "params"), (["out"], POINTER(c_void_p), "iface")),
        COMMETHOD([], HRESULT, "OpenPropertyStore", (["in"], wintypes.DWORD, "access"),
                  (["out"], POINTER(POINTER(IPropertyStore)), "store")),
        COMMETHOD([], HRESULT, "GetId", (["out"], POINTER(c_void_p), "id")),
        COMMETHOD([], HRESULT, "GetState", (["out"], POINTER(wintypes.DWORD), "state")),
    ]


class IMMDeviceCollection(IUnknown):
    _iid_ = GUID("{0BD7A1BE-7A1A-44DB-8397-CC5392387B5E}")
    _methods_ = [
        COMMETHOD([], HRESULT, "GetCount", (["out"], POINTER(wintypes.UINT), "count")),
        COMMETHOD([], HRESULT, "Item", (["in"], wintypes.UINT, "i"), (["out"], POINTER(POINTER(IMMDevice)), "dev")),
    ]


class IMMDeviceEnumerator(IUnknown):
    _iid_ = GUID("{A95664D2-9614-4F35-A746-DE8DB63617E6}")
    _methods_ = [
        COMMETHOD([], HRESULT, "EnumAudioEndpoints", (["in"], c_int, "flow"), (["in"], wintypes.DWORD, "mask"),
                  (["out"], POINTER(POINTER(IMMDeviceCollection)), "devs")),
        COMMETHOD([], HRESULT, "GetDefaultAudioEndpoint", (["in"], c_int, "flow"), (["in"], c_int, "role"),
                  (["out"], POINTER(POINTER(IMMDevice)), "dev")),
        COMMETHOD([], HRESULT, "GetDevice", (["in"], wintypes.LPCWSTR, "id"),
                  (["out"], POINTER(POINTER(IMMDevice)), "dev")),
    ]


CLSID_MMDeviceEnumerator = GUID("{BCDE0395-E52F-467C-8E3D-C4579291692E}")


class IAudioSessionControl2(IUnknown):
    _iid_ = GUID("{bfb7ff88-7239-4fc9-8fa2-07c950be9c6d}")
    _methods_ = [
        COMMETHOD([], HRESULT, "GetState", (["out"], POINTER(c_int), "state")),
        *[COMMETHOD([], HRESULT, n) for n in ("GetDisplayName", "SetDisplayName", "GetIconPath", "SetIconPath",
                                              "GetGroupingParam", "SetGroupingParam",
                                              "RegisterAudioSessionNotification", "UnregisterAudioSessionNotification",
                                              "GetSessionIdentifier", "GetSessionInstanceIdentifier")],
        COMMETHOD([], HRESULT, "GetProcessId", (["out"], POINTER(wintypes.DWORD), "pid")),
    ]


class IAudioSessionEnumerator(IUnknown):
    _iid_ = GUID("{E2F5BB11-0570-40CA-ACDD-3AA01277DEE8}")
    _methods_ = [
        COMMETHOD([], HRESULT, "GetCount", (["out"], POINTER(c_int), "count")),
        COMMETHOD([], HRESULT, "GetSession", (["in"], c_int, "i"), (["out"], POINTER(POINTER(IUnknown)), "session")),
    ]


class IAudioSessionManager2(IUnknown):
    _iid_ = GUID("{77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F}")
    _methods_ = [
        COMMETHOD([], HRESULT, "GetAudioSessionControl"),
        COMMETHOD([], HRESULT, "GetSimpleAudioVolume"),
        COMMETHOD([], HRESULT, "GetSessionEnumerator", (["out"], POINTER(POINTER(IAudioSessionEnumerator)), "e")),
    ]


def _policy_methods() -> list:
    # 没写进文档的「设为默认设备」接口（声音设置面板自己用的）。只用到 SetDefaultEndpoint，其他占位
    p = c_void_p
    return [
        COMMETHOD([], HRESULT, "GetMixFormat", (["in"], p), (["in"], p)),
        COMMETHOD([], HRESULT, "GetDeviceFormat", (["in"], p), (["in"], c_int), (["in"], p)),
        COMMETHOD([], HRESULT, "SetDeviceFormat", (["in"], p), (["in"], p), (["in"], p)),
        COMMETHOD([], HRESULT, "GetProcessingPeriod", (["in"], p), (["in"], c_int), (["in"], p), (["in"], p)),
        COMMETHOD([], HRESULT, "SetProcessingPeriod", (["in"], p), (["in"], p)),
        COMMETHOD([], HRESULT, "GetShareMode", (["in"], p), (["in"], p)),
        COMMETHOD([], HRESULT, "SetShareMode", (["in"], p), (["in"], p)),
        COMMETHOD([], HRESULT, "GetPropertyValue", (["in"], p), (["in"], p), (["in"], p)),
        COMMETHOD([], HRESULT, "SetPropertyValue", (["in"], p), (["in"], p), (["in"], p)),
        COMMETHOD([], HRESULT, "SetDefaultEndpoint", (["in"], wintypes.LPCWSTR, "id"), (["in"], c_int, "role")),
        COMMETHOD([], HRESULT, "SetEndpointVisibility", (["in"], p), (["in"], c_int)),
    ]


class IPolicyConfigVista(IUnknown):
    _iid_ = GUID("{568b9108-44bf-40b4-9006-86afe5b5a620}")
    _methods_ = _policy_methods()


class IPolicyConfig(IUnknown):
    # Windows 7 以后的版本，比 Vista 版在 SetDeviceFormat 前多一个 ResetDeviceFormat
    _iid_ = GUID("{f8679f50-850a-41cf-9c72-430f290290c8}")
    _methods_ = (_policy_methods()[:2] + [COMMETHOD([], HRESULT, "ResetDeviceFormat", (["in"], c_void_p))]
                 + _policy_methods()[2:])


CLSID_PolicyConfigVista = GUID("{294935CE-F637-4E7C-A41B-AB255460B862}")
CLSID_PolicyConfig = GUID("{870af99c-171d-4f9e-af0d-e63df40c5bc9}")

_ole32 = ctypes.WinDLL("ole32")
_ole32.CoTaskMemFree.argtypes = [c_void_p]
_ole32.PropVariantClear.argtypes = [c_void_p]


def com_init() -> None:
    try:
        comtypes.CoInitializeEx(comtypes.COINIT_MULTITHREADED)
    except OSError:
        pass  # 这个线程已经初始化过了


def _enumerator() -> IMMDeviceEnumerator:
    return comtypes.CoCreateInstance(CLSID_MMDeviceEnumerator, IMMDeviceEnumerator, CLSCTX_ALL)


def _device_id(dev: IMMDevice) -> str:
    p = dev.GetId()
    try:
        return ctypes.wstring_at(p)
    finally:
        _ole32.CoTaskMemFree(p)


def _get_string(store: IPropertyStore, key: PROPERTYKEY) -> str:
    pv = PROPVARIANT()
    try:
        store.GetValue(byref(key), byref(pv))
        return ctypes.wstring_at(pv.p) if pv.vt == VT_LPWSTR and pv.p else ""
    except comtypes.COMError:
        return ""
    finally:
        _ole32.PropVariantClear(byref(pv))


class Endpoint:
    def __init__(self, dev_id: str, flow: int, desc: str, friendly: str, interface: str) -> None:
        self.id, self.flow, self.desc, self.friendly, self.interface = dev_id, flow, desc, friendly, interface

    def __repr__(self) -> str:
        return f"<{'录音' if self.flow else '播放'} {self.friendly}>"


def endpoints(flow: int) -> list[Endpoint]:
    out = []
    devs = _enumerator().EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE)
    for i in range(devs.GetCount()):
        d = devs.Item(i)
        store = d.OpenPropertyStore(STGM_READ)
        out.append(Endpoint(_device_id(d), flow, _get_string(store, PKEY_DEVICE_DESC),
                            _get_string(store, PKEY_FRIENDLY_NAME), _get_string(store, PKEY_INTERFACE_NAME)))
    return out


def cable_endpoints() -> tuple[Endpoint | None, Endpoint | None]:
    """VB-CABLE 的（写入端, 录音端）。写入端有两个时挑 2 声道那个，不要「CABLE In 16ch」"""
    write = [e for e in endpoints(E_RENDER) if e.interface == CABLE_INTERFACE]
    write.sort(key=lambda e: bool(re.search(r"16\s*ch", e.desc, re.I)))
    record = [e for e in endpoints(E_CAPTURE) if e.interface == CABLE_INTERFACE]
    return (write[0] if write else None), (record[0] if record else None)


def default_endpoint(flow: int, role: int) -> str | None:
    try:
        return _device_id(_enumerator().GetDefaultAudioEndpoint(flow, role))
    except comtypes.COMError:
        return None


def set_default_endpoint(dev_id: str, roles=ROLES) -> None:
    try:
        policy = comtypes.CoCreateInstance(CLSID_PolicyConfigVista, IPolicyConfigVista, CLSCTX_ALL)
    except (comtypes.COMError, OSError):
        policy = comtypes.CoCreateInstance(CLSID_PolicyConfig, IPolicyConfig, CLSCTX_ALL)
    for r in roles:
        policy.SetDefaultEndpoint(dev_id, r)


def active_sessions(dev_id: str) -> list[int]:
    """正在用这个设备录音 / 放音的进程号"""
    dev = _enumerator().GetDevice(dev_id)
    p = dev.Activate(byref(IAudioSessionManager2._iid_), CLSCTX_ALL, None)
    mgr = ctypes.cast(p, POINTER(IAudioSessionManager2))
    out = []
    try:
        e = mgr.GetSessionEnumerator()
        for i in range(e.GetCount()):
            s = e.GetSession(i).QueryInterface(IAudioSessionControl2)
            if s.GetState() == 1:  # AudioSessionStateActive
                out.append(s.GetProcessId())
    finally:
        mgr.Release()
    return out


def rename(dev_id: str, desc: str) -> None:
    """改设备名（声音设置里显示的那个）。要管理员权限"""
    store = _enumerator().GetDevice(dev_id).OpenPropertyStore(STGM_READWRITE)
    buf = ctypes.create_unicode_buffer(desc)
    pv = PROPVARIANT()
    pv.vt = VT_LPWSTR
    pv.p = ctypes.cast(buf, c_void_p)
    store.SetValue(byref(PKEY_DEVICE_DESC), byref(pv))
    store.Commit()


def setup_devices() -> list[str]:
    """安装时（管理员）跑一次：给虚拟声卡改名；装驱动时被改成默认的播放 / 录音设备换回去"""
    com_init()
    notes = []
    write, record = cable_endpoints()
    if not write or not record:
        return ["没有找到 VB-CABLE 虚拟声卡"]
    for e, name in ((write, WRITE_NAME), (record, RECORD_NAME)):
        if e.desc != name:
            rename(e.id, name)
            notes.append(f"改名：{e.desc} → {name}")
    for flow, cable in ((E_RENDER, write.id), (E_CAPTURE, record.id)):
        others = [e for e in endpoints(flow) if e.interface != CABLE_INTERFACE]
        fallback = default_endpoint(flow, 2)          # 「通信」默认设备一般没被动过
        if fallback in (None, cable) or all(e.id != fallback for e in others):
            fallback = others[0].id if others else None
        for role in (0, 1):
            if default_endpoint(flow, role) == cable and fallback:
                set_default_endpoint(fallback, (role,))
                notes.append(f"{'播放' if flow == E_RENDER else '录音'}默认设备从虚拟声卡换回 "
                             + next(e.friendly for e in others if e.id == fallback))
    return notes


# ---------------------------------------------------------------- 手机麦克风

class PhoneMic:
    def __init__(self, state_dir: str) -> None:
        self.state_file = os.path.join(state_dir, "mic_state.json")
        self.pool = concurrent.futures.ThreadPoolExecutor(max_workers=1, thread_name_prefix="mic",
                                                          initializer=com_init)
        self.lock = threading.Lock()
        self.buf = bytearray()
        self.primed = False
        self.active = False
        self.received = 0
        self.stream = None
        self.write: Endpoint | None = None
        self.record: Endpoint | None = None
        self._stop_timer: threading.Timer | None = None
        self._restore_timer: threading.Timer | None = None
        self.available = False
        self.pool.submit(self._startup).result()

    def _startup(self) -> None:
        self._restore()
        self._find()

    def _find(self) -> None:
        try:
            self.write, self.record = cable_endpoints()
        except Exception:
            log.exception("找虚拟声卡出错")
            self.write = self.record = None
        self.available = bool(self.write and self.record)
        log.info("手机麦克风：%s", "可以用（VB-CABLE）" if self.available else "没装 VB-CABLE，用电脑自己的麦克风")

    # ----- 对外（任意线程）

    def begin(self) -> concurrent.futures.Future:
        """开始接收手机的声音。future 的结果：None = 用不了（退回电脑自己的麦克风），否则是按语音键前该等的秒数"""
        return self.pool.submit(self._begin)

    def push(self, pcm: bytes) -> None:
        with self.lock:
            if not self.active:
                return
            self.buf += pcm
            self.received += len(pcm) // 2
            if not self.primed and len(self.buf) >= int(MIC_RATE * PRIME_SECONDS) * 2:
                self.primed = True

    def pending_seconds(self) -> float:
        with self.lock:
            return len(self.buf) / 2 / MIC_RATE

    def end(self) -> None:
        """松手：放完缓冲里的声音，1.5 秒后关声音流，2 秒后把系统麦克风换回去（这中间又按下就接着用）"""
        with self.lock:
            if not self.active:
                return
            self.active = False
            n = self.received
            self.primed = True
        log.info("手机麦克风：这次收到 %.1f 秒声音", n / MIC_RATE)
        self._schedule()

    def cancel(self) -> None:
        with self.lock:
            self.buf.clear()
        self.end()

    def shutdown(self) -> None:
        try:
            self.pool.submit(self._stop_and_restore).result(timeout=3)
        except Exception:
            pass

    # ----- mic 线程

    def _schedule(self) -> None:
        for t in (self._stop_timer, self._restore_timer):
            if t:
                t.cancel()
        self._stop_timer = threading.Timer(1.5, lambda: self.pool.submit(self._stop_stream))
        self._restore_timer = threading.Timer(2.0, lambda: self.pool.submit(self._restore_if_idle))
        for t in (self._stop_timer, self._restore_timer):
            t.daemon = True
            t.start()

    def _begin(self) -> float | None:
        for t in (self._stop_timer, self._restore_timer):
            if t:
                t.cancel()
        if not self.available:
            self._find()  # 也许刚装好
        if not self.available:
            return None
        try:
            self._switch_input()
            if self.stream is None:
                self._open_stream()
        except Exception:
            log.exception("手机麦克风开不了，这次用电脑自己的麦克风")
            self._stop_and_restore()
            return None
        with self.lock:
            self.buf.clear()
            self.primed = False
            self.received = 0
            self.active = True
        return 0.15

    def _switch_input(self) -> None:
        current = {r: default_endpoint(E_CAPTURE, r) for r in ROLES}
        if not os.path.exists(self.state_file):
            # 已经是手机麦克风（上次没换回去）的角色就不记
            saved = {str(r): v for r, v in current.items() if v and v != self.record.id}
            with open(self.state_file, "w", encoding="utf-8") as f:
                json.dump(saved, f)
        if any(v != self.record.id for v in current.values()):
            set_default_endpoint(self.record.id)
            log.info("按住说话：系统录音设备临时切到手机麦克风")

    def _restore(self) -> None:
        """把系统录音设备换回按住说话之前的"""
        try:
            with open(self.state_file, encoding="utf-8") as f:
                saved = json.load(f)
        except (OSError, ValueError):
            return
        try:
            alive = {e.id for e in endpoints(E_CAPTURE)}
            for r, dev_id in saved.items():
                if dev_id in alive and default_endpoint(E_CAPTURE, int(r)) != dev_id:
                    set_default_endpoint(dev_id, (int(r),))
            log.info("系统录音设备已换回原来的")
        except Exception:
            log.exception("换回录音设备出错")
        try:
            os.remove(self.state_file)
        except OSError:
            pass

    def _restore_if_idle(self) -> None:
        if not self.active:
            self._restore()

    def _open_stream(self) -> None:
        import sounddevice as sd
        idx = self._output_index(sd)
        if idx is None:
            # 声卡是 Remo 启动之后才装 / 改名的：PortAudio 要重新初始化才看得到
            sd._terminate()
            sd._initialize()
            idx = self._output_index(sd)
        if idx is None:
            raise RuntimeError("PortAudio 里找不到虚拟声卡")
        self.stream = sd.RawOutputStream(samplerate=MIC_RATE, channels=1, dtype="int16", device=idx,
                                         latency="low", callback=self._callback,
                                         extra_settings=sd.WasapiSettings(auto_convert=True))
        self.stream.start()

    @staticmethod
    def _output_index(sd) -> int | None:
        # PortAudio 把中文设备名弄成了乱码，只认括号里的接口名；不要 16 声道那个
        for i, d in enumerate(sd.query_devices()):
            if (d["max_output_channels"] > 0 and d["name"].endswith(f"({CABLE_INTERFACE})")
                    and "16ch" not in d["name"].lower()
                    and sd.query_hostapis(d["hostapi"])["name"] == "Windows WASAPI"):
                return i
        return None

    def _callback(self, outdata, frames, _time, _status) -> None:
        n = frames * 2
        with self.lock:
            if not self.primed:
                take = b""
            else:
                take = bytes(self.buf[:n])
                del self.buf[:n]
        outdata[:len(take)] = take
        if len(take) < n:
            outdata[len(take):] = b"\0" * (n - len(take))

    def _stop_stream(self) -> None:
        if self.active or self.stream is None:
            return
        try:
            self.stream.stop()
            self.stream.close()
        except Exception:
            pass
        self.stream = None

    def _stop_and_restore(self) -> None:
        with self.lock:
            self.active = False
        self._stop_stream()
        self._restore()


if __name__ == "__main__":
    # install.ps1（管理员）调用：python winaudio.py --setup
    import sys
    if "--setup" in sys.argv:
        for line in setup_devices():
            print(line)
    else:
        com_init()
        for flow in (E_RENDER, E_CAPTURE):
            for e in endpoints(flow):
                print(e, "|", e.desc, "|", e.interface)
