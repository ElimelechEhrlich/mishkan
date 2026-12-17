// The setup message a parent pastes into Muse, read from the public package at build time so the
// app and muse-package/SETUP_MESSAGE.md never differ (lib/museSetup.ts takes the part to copy).
export { default as museSetupFile } from '../../muse-package/SETUP_MESSAGE.md?raw';
