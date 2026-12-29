# TB710FU 触控控制板与锁屏套件

本套件包含 OPDTouchControl、桌面虚拟键盘、可选拼音输入法，以及 PIN、手势和系统密码界面。数字键和九宫格移植自 [OPPO Pad Mini 的 OPDUnlock](https://github.com/GuangYiDing/OPPO-Pad-Mini-macOS-Release/tree/4200d48fac1e9064a6a09f0dcbd024b4d8898b75/tools/tablet/OPDUnlock/Plugin)。源代码和二进制分发均需保留 [OPPO 许可](LICENSE.OPPO)。控制板沿用本仓库的实体 Pogo 键盘、触控板和屏幕触控接口。

## 避免锁屏时多出一套键盘

在已启用 OPD 触控解锁的设备上，本地验证时由用户主动关闭下表中的两个旧开关。这样保留了 OPPO 系统密码页自带的触摸键盘和桌面虚拟键盘。仍需使用系统辅助键盘的用户可以保留原设置。

| 开关 | 作用范围 |
| --- | --- |
| OPD 控制板 → 虚拟键盘 → 系统锁屏与登录 → 系统锁屏时自动弹出辅助功能键盘 | 当前用户的 `TBLockAccessibilityKeyboard`。默认关闭。只有显式打开、已确认触控解锁关闭且没有外接键盘时，控制板才会在已登录会话的锁屏上请求系统辅助键盘。 |
| 系统设置 → 锁屏 → 无障碍选项 → 无障碍键盘 | 登录窗口的 `accessibilitySettings.virtualKeyboardOnOff`。影响所有用户。控制板中的链接仅打开系统设置，修改需用户自行确认。 |

两项都与桌面的输入框自动弹出设置分开。控制板速览和触控解锁卡片的锁形按钮共用同一入口。触控解锁不可用时仍可使用系统锁屏。PIN 或手势不可用时保留系统密码入口。系统菜单锁屏、登录窗口、显示器唤醒和冷启动应分别验证。

## 构建和检查

在配置好 Xcode、macOS 26 或更新 SDK 和 Python 3 的 Apple Silicon Mac 上，从仓库根目录运行。将 `OUT` 指向尚不存在的新目录。以下命令只构建和测试，不注册登录插件、安装输入法或修改系统设置。

```sh
set -eu
: "${OUT:?choose a new output directory on the build volume}"
suite=tools/tb710fu-touch-suite
mkdir "$OUT"
OPD_TEST_CONTROL_WINDOW=1 bash "$suite/build-only.sh" "$OUT/suite" --render
bash "$suite/tests/render-opd-root.sh" "$OUT/render"
bash "$suite/tests/build-touch-preview.sh" "$OUT/preview" --render
codesign --verify --deep --strict "$OUT/suite/OPDTouchControl/OPDTouchControl.app"
codesign --verify --strict "$OUT/suite/OPDUnlock/OPDUnlockPlugin.bundle"
```

- `build-only.sh` 检查触控、旋转、键盘、唤醒、权限缺失和隔离安装回退。设置 `OPD_TEST_CONTROL_WINDOW=1` 可检查隐藏窗口的六页布局。`--render` 另做键盘和音频设置视图的离屏检查。窗口和渲染测试使用可访问图形会话的构建环境。
- 可选拼音输入法需要 librime 和 rime-ice。将 `RIME_PREFIX` 指向含 `include/rime_api.h` 和 `lib/librime.dylib` 的安装目录，`RIME_ICE_DIR` 指向含 `rime_ice.schema.yaml` 的资源目录，再给 `build-only.sh` 增加 `--with-rime`。单独更新控制板时保留原输入法、登录配置、启动项、插件及守护进程。
- `render-opd-root.sh` 用合成状态检查正式锁屏视图和系统密码回退。`build-touch-preview.sh` 构建独立试用程序。试用页和离屏渲染均不连接系统认证服务。交互试用只使用示例数字或图案。
- 仓库主机检查从根目录运行 `python3 scripts/run-host-tests.py`。它覆盖触控坐标、登录通信、键盘状态和传感器回放。原生应用构建、签名、触摸解锁与实际登录仍需单独验证。

## 实机复核

分别从控制板和系统菜单锁屏，核对 PIN、手势、系统密码入口及解锁后的桌面键盘。记录各入口到界面实际可见的时间。插件排出窗口的时刻不能代表屏幕已显示首帧。不要记录按键、手势轨迹或账户信息。

从控制板和 IMU 分别发起四向旋转，核对内屏角度、缩放、触控坐标、外屏和睡眠唤醒。重力向量有效时优先使用重力，平放保持方向，重力不可用时回退到加速度。直接调用显示工具只能测显示链。配对手写笔时应暂停电量扫描，结束后确认可选电量读取恢复。
