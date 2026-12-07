import { writable } from 'svelte/store';

export type Theme = 'dark' | 'light';
const KEY = 'sanser-theme';

function stored(): Theme {
  try { return localStorage.getItem(KEY) === 'light' ? 'light' : 'dark'; } catch { return 'dark'; }
}

/** Look of the desktop app. Kept on this computer only, not in the synced preferences. */
export const theme = writable<Theme>(stored());

export function applyTheme(value: Theme): void {
  document.documentElement.dataset.theme = value;
  document.documentElement.style.colorScheme = value;
}

export function setTheme(value: Theme): void {
  theme.set(value);
  applyTheme(value);
  try { localStorage.setItem(KEY, value); } catch { /* private storage: this launch only */ }
}
