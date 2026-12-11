require "termisu"

# 键位语义层（M7.8-WP1 #580）：终端原始字节与语义键之间的唯一映射表。
#
# 旧 `keys.cr` 已被 termisu 取代（raw / alt-screen / resize / 输入解析），
# 但**键位语义**是本仓库自己的契约（`console_spec` 与 `app.cr` 按键位分支），
# 不能随底座替换而漂移。因此本文件保留同一组 `Key` 取值，并提供两条输入通道：
#
# - 真实 TTY：termisu 的 `Event::Key` 经 `KeyMap.from_termisu` 归一化；
# - 注入 IO（headless / 管道 / `sebas tui` 非 TTY 降级）：`KeyDecoder` 直接解字节。
#
# 第二条通道是必需的：termisu 的 `Input::Parser` 绑定 `Reader`（fd 级，
# Windows 走 `ReadConsoleInputExW`），在 `IO.pipe` / `IO::Memory` 上不可用。
module Sebas
  module Admin
    module TUI
      module Backdrop
        # 语义键：与旧 `Keys::Kind` 一一对应，顺序无关，取值集合不变。
        enum Key
          Char
          Enter
          Backspace
          Delete
          Left
          Right
          Up
          Down
          PageUp
          PageDown
          Home
          End
          Tab
          Escape
          CtrlC
          CtrlE
          CtrlA
          CtrlP
          CtrlT
          CtrlN
          CtrlD
          CtrlR
          CtrlL
          CtrlU
          Unknown
        end

        # 语义键事件：`modifiers` 携带 Ctrl/Alt/Shift/Meta 组合信息。
        #
        # 组合键不再往 `Key` 里堆变体（那会让 19 项语义键表膨胀成 4 倍，且
        # 上层分支要逐个判断）；语义键仍是唯一判据，需要组合信息的地方显式读
        # `modifiers`。`CtrlC/CtrlE/CtrlA/CtrlP` 四个历史语义键保留为
        # 「Ctrl + 该字母」的便捷别名，二者同时成立。
        record KeyEvent, key : Key, char : Char?,
          modifiers : Termisu::Input::Modifier = Termisu::Input::Modifier::None

        # 鼠标键位（只区分本仓库用到的：左键、滚轮上下、释放）
        enum MouseButton
          Left
          Middle
          Right
          WheelUp
          WheelDown
          Release
          None
        end

        # 鼠标事件：行列均为 **0 基**（上层按 Grid 坐标命中），motion 表示拖动经过。
        record MouseEvent, button : MouseButton, column : Int32, row : Int32, motion : Bool = false

        # 括号粘贴事件：整段文本一次进入输入框，绝不拆成逐行 Enter。
        record PasteEvent, text : String

        alias InputEvent = KeyEvent | PasteEvent | MouseEvent

        def self.char_event(char : Char,
                            modifiers : Termisu::Input::Modifier = Termisu::Input::Modifier::None) : KeyEvent
          KeyEvent.new(Key::Char, char, modifiers)
        end

        def self.key_event(key : Key,
                           modifiers : Termisu::Input::Modifier = Termisu::Input::Modifier::None) : KeyEvent
          KeyEvent.new(key, nil, modifiers)
        end

        # termisu 事件 → 语义键。只做映射，不做状态判断（状态在 `ConsoleState`）。
        module KeyMap
          extend self

          def from_termisu(event : Termisu::Event::Key) : KeyEvent
            key = event.key
            modifiers = event.modifiers
            return ctrl_event(key, modifiers) if event.ctrl?
            char = event.char
            return Backdrop.char_event(char, modifiers) if char && !control_key?(key)
            plain_event(key, char, modifiers)
          end

          # Ctrl 组合只认本仓库用到的六个；其余一律 Unknown，避免把
          # 「Ctrl+任意键」误当成普通字符塞进输入框。
          private def ctrl_event(key : Termisu::Input::Key,
                                 modifiers : Termisu::Input::Modifier) : KeyEvent
            case key
            when .lower_c?, .upper_c? then Backdrop.key_event(Key::CtrlC, modifiers)
            when .lower_e?, .upper_e? then Backdrop.key_event(Key::CtrlE, modifiers)
            when .lower_a?, .upper_a? then Backdrop.key_event(Key::CtrlA, modifiers)
            when .lower_p?, .upper_p? then Backdrop.key_event(Key::CtrlP, modifiers)
            when .lower_t?, .upper_t? then Backdrop.key_event(Key::CtrlT, modifiers)
            when .lower_n?, .upper_n? then Backdrop.key_event(Key::CtrlN, modifiers)
            when .lower_d?, .upper_d? then Backdrop.key_event(Key::CtrlD, modifiers)
            when .lower_r?, .upper_r? then Backdrop.key_event(Key::CtrlR, modifiers)
            when .lower_l?, .upper_l? then Backdrop.key_event(Key::CtrlL, modifiers)
            when .lower_u?, .upper_u? then Backdrop.key_event(Key::CtrlU, modifiers)
            else                           Backdrop.key_event(Key::Unknown, modifiers)
            end
          end

          private def control_key?(key : Termisu::Input::Key) : Bool
            case key
            when .enter?, .tab?, .backspace?, .escape? then true
            else                                            false
            end
          end

          private def plain_event(key : Termisu::Input::Key, char : Char?,
                                  modifiers : Termisu::Input::Modifier) : KeyEvent
            special = special_key(key)
            return Backdrop.key_event(special, modifiers) if special
            char ? Backdrop.char_event(char, modifiers) : Backdrop.key_event(Key::Unknown, modifiers)
          end

          # 导航/编辑类按键到语义键的固定映射（查表，避免高位分支）
          private SPECIAL_KEYS = {
            Termisu::Input::Key::Enter     => Key::Enter,
            Termisu::Input::Key::Tab       => Key::Tab,
            Termisu::Input::Key::Backspace => Key::Backspace,
            Termisu::Input::Key::Escape    => Key::Escape,
            Termisu::Input::Key::Delete    => Key::Delete,
            Termisu::Input::Key::Up        => Key::Up,
            Termisu::Input::Key::Down      => Key::Down,
            Termisu::Input::Key::Left      => Key::Left,
            Termisu::Input::Key::Right     => Key::Right,
            Termisu::Input::Key::Home      => Key::Home,
            Termisu::Input::Key::End       => Key::End,
            Termisu::Input::Key::PageUp    => Key::PageUp,
            Termisu::Input::Key::PageDown  => Key::PageDown,
          }

          private def special_key(key : Termisu::Input::Key) : Key?
            SPECIAL_KEYS[key]?
          end
        end
      end
    end
  end
end
