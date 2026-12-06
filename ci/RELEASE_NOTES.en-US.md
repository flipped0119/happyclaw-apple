## New Features
- Multi-Engine Voice Dictation & On-Demand Offline ASR: Replaced Apple-only dictation with a full Voice Input hub supporting HappyClaw server transcription (e.g., self-hosted Qwen3-ASR 1.7B), custom OpenAI-compatible ASR (SiliconFlow SenseVoiceSmall / Groq / OpenAI), ByteDance Doubao Streaming ASR 2.0 (SAUC WebSocket), and on-demand downloadable open-source offline `sherpa-onnx` models (SenseVoice-Small / Paraformer-ZH int8, 0 MB in initial IPA) with live audio level waveforms and long-press engine switching
- Full Theme System Beyond Colors: Independent Light/Dark theme pairing, live rich conversation theme gallery (headings, quotes, tables, Swift & Diff blocks), code line-wrap toggle, dedicated code font size (10-24pt), scene-wide Dynamic Type scaling, long user bubble auto-folding, and customizable brand halo accents
- Immersive Chat Layout: Automatically hides the bottom tab bar on iPhone inside active conversations and streamlines navigation to 4 focused tabs
- Universal Server Compatibility: Seamless login against both stock and enhanced HappyClaw servers with smart HTTP/HTTPS normalization and a live connection test button

## Performance
- Faster Sync & Media: WebSocket resumable replay with compression, single-RTT session hydration, ETag 304 caching, and on-demand full-resolution image loading

## Bug Fixes
- Fixed stock HappyClaw login dual Set-Cookie parsing, ATS HTTP restrictions on LAN/Tailscale hosts, and reverse-proxy Origin mismatches
- Fixed image lightbox memory spikes, streaming status bar overlap, theme-switching stability, and bottom-scroll anchoring
