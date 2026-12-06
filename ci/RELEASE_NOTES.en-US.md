## New Features
- Immersive Chat Layout: Automatically hides the bottom tab bar on iPhone when inside an active conversation for maximum reading and typing space, with a streamlined 4-tab layout merging workspaces and chats
- Universal Server Compatibility & Diagnostics: Seamless login against both stock and enhanced HappyClaw servers, smart HTTP/HTTPS normalization for LAN and Tailscale hosts, plus a built-in connection test button
- Passkey & QR Pairing: Dedicated Face ID / Touch ID passkey sign-in with graceful capability detection alongside 120-second single-use QR pairing
- 7 Dual-Mode Palettes & 5-Step Text Sizing: Added Paper, Midnight, Ocean, and Iris themes with dedicated code backgrounds, 4 font families, and 5 reading size presets
- Native Polish & Controls: Voice dictation input, copyable syntax-labeled code blocks, live breathing agent orb with elapsed timer, long-press quote/selectable text, relative session timestamps, and Face ID app lock

## Performance
- Faster Sync & Media: WebSocket resumable replay with compression, single-RTT session hydration, ETag 304 caching, and on-demand full-resolution image loading with bounded memory cache

## Bug Fixes
- Fixed stock HappyClaw login failures caused by dual Set-Cookie header parsing, ATS HTTP restrictions on LAN/Tailscale hosts, and reverse-proxy Origin mismatches
- Fixed image lightbox memory spikes, streaming status bar overlap, theme-switching stability, and bottom-scroll anchoring
