import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { expect, it } from 'vitest';
import { DEFAULT_PREFERENCES } from '../stores/preferences';

// The Rust side rejects unknown preference fields, so a new field in the app
// must reach `src-tauri/src/models.rs` too, or saving fails at startup.
// `cargo test` reads the same file and saves it through the Rust model.
// Vitest runs from apps/desktop.
const fixture = resolve(process.cwd(), 'src-tauri/tests/fixtures/default-preferences.json');

function shape(value: unknown): unknown {
  if (Array.isArray(value)) return [];
  if (value && typeof value === 'object') {
    return Object.fromEntries(Object.entries(value).sort(([a], [b]) => a.localeCompare(b)).map(([key, item]) => [key, shape(item)]));
  }
  return typeof value;
}

it('the Rust preference fixture has every field the app saves', () => {
  const saved = JSON.parse(readFileSync(fixture, 'utf8')) as unknown;
  expect(shape(saved)).toEqual(shape({ ...DEFAULT_PREFERENCES, serverUrl: 'https://sanser.example' }));
});
