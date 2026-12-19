# Direct — Native macOS AI Voice & Screen Agent

**Direct** is a native Swift / SwiftUI macOS menu-bar desktop agent inspired by Freefall. Speak or type what you want, and Direct inspects your screen and Accessibility tree, plans atomic steps with your chosen local or cloud AI model, and executes them with built-in safety guardrails.

## Key Features
- **4 Operating Modes**
  - **Dry-run**: Plans and previews every step without clicking or typing.
  - **Background**: Acts inside the target app using macOS Accessibility (`AXUIElement`) while your cursor stays put.
  - **Drive**: Full `CGEvent` mouse and keyboard control; touching the mouse or keyboard immediately pauses the agent (with Normal and Assistive/Head-Pointer tolerance settings).
  - **Guide**: Flies **The Drop** companion orb to the target UI element and explains out loud without clicking.
- **The Drop (On-Screen Companion)**: Click-through floating overlay that flies to the exact coordinates of each action and shifts color/shape for Idle, Listening, Thinking, Working, Guiding, Waiting for OK, Paused, Error, and Done.
- **Instant Offline Commands**: `"scroll down"`, `"scroll up"`, `"next tab"`, `"previous tab"`, `"new tab"`, `"close tab"`, `"copy"`, `"paste"`, `"undo"`, `"refresh"`, `"open <App>"` run immediately with zero model latency.
- **Multi-Provider Support (Zero Python Required)**:
  - **Demo (Offline)**: Scripted rehearsal mode with no API key.
  - **oMLX (Local)**: Pre-configured for `127.0.0.1:8002/v1` with model auto-detection.
  - **Ollama (Local)** & **LM Studio (Local)**
  - **OpenAI-Compatible**, **Anthropic Messages**, and **Google Gemini** APIs.
- **Privacy & Safety**:
  - **Private App Scope**: Lock capture to a single app window instead of the whole screen.
  - **Password Field Redaction**: `AXSecureTextField` values are never read or transmitted.
  - **Confirmation Countdown**: Pauses before risky steps (send, delete, pay, passwords) with **Cancel** / **Run Now**.
  - **Emergency Stop**: Press `Esc` twice within 0.8 seconds to halt immediately and release all held keys.
- **Voice & Spoken Replies**: `⌃Space` push-to-talk (plus optional Live Voice mode with silence detection) and optional spoken replies via `AVSpeechSynthesizer`.
- **Local Developer API (`127.0.0.1:47821`)**: `GET /health`, `GET /status`, `GET /screen/elements`, `POST /tasks`, `POST /stop`.

## Build & Run
```bash
make app
open build/Direct.app
```

## Permissions
Open **Direct → Settings (gear icon) → Permissions** to grant:
1. **Accessibility** (required for Background mode, Drive clicks, and UI element discovery)
2. **Screen Recording** (required for vision screenshots)
3. **Microphone & Speech Recognition** (required for `⌃Space` voice commands)
# direct
# direct
# direct
