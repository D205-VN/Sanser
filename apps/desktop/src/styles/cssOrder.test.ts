import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { expect, it } from 'vitest';

// Vite puts a stylesheet that two entries import into a shared chunk, and that chunk
// loads before the main window's own CSS. In 2.4.2 voice-window.ts imported glass.css,
// so the older titlebar rules overrode the glass ones and the title bar fell into the page.
// Shared stylesheets must therefore hold only variables, never rules that compete.
const here = (path: string) => resolve(__dirname, path);
const cssImports = (entry: string) => [...readFileSync(here(`../${entry}`), 'utf8').matchAll(/import\s+'\.\/styles\/([\w-]+\.css)'/g)].map((match) => match[1] ?? '');

it('only shares variable-only stylesheets between windows', () => {
  const main = new Set(cssImports('main.ts'));
  for (const entry of ['voice-window.ts', 'annotation-window.ts']) {
    for (const file of cssImports(entry).filter((name) => main.has(name))) {
      const selectors = [...readFileSync(here(file), 'utf8').replace(/\/\*[\s\S]*?\*\//g, '').matchAll(/([^{}]+)\{/g)].map((match) => (match[1] ?? '').trim());
      expect(selectors.every((selector) => /^:root(\[data-theme='\w+'\])?$/.test(selector)), `${entry} shares ${file}`).toBe(true);
    }
  }
});

it('loads the glass design after the older stylesheets', () => {
  const order = cssImports('main.ts');
  expect(order.indexOf('glass.css')).toBe(order.length - 1);
  expect(order.indexOf('glass-vars.css')).toBeLessThan(order.indexOf('glass.css'));
});
