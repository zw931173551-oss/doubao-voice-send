#!/bin/zsh
# 编译，安装到“应用程序”，然后启动
set -eu
cd "${0:A:h}"
name="豆包语音发送"
if ! xcode-select -p >/dev/null 2>&1; then
  echo "还没有安装 Xcode 命令行工具。请先运行：xcode-select --install"
  exit 1
fi
if [ ! -d "/Library/Input Methods/DoubaoIme.app" ]; then
  echo "提醒：没有找到豆包输入法 Mac 版，请先安装并把语音快捷键设为右 Option。"
fi
./build.sh
pkill -x DoubaoChatSender 2>/dev/null && sleep 1 || true
rm -rf "/Applications/$name.app"
ditto "build/$name.app" "/Applications/$name.app"
open "/Applications/$name.app"
echo "已安装。请在“系统设置 → 隐私与安全性 → 辅助功能”里打开“$name”。"
