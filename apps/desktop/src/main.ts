import { mount } from 'svelte';
import App from './App.svelte';
import './app.css';
import './styles/tokens.css';
import './styles/workspace.css';
import './styles/refresh.css';
import './styles/glass-vars.css';
import './styles/glass.css';
import { applyTheme, theme } from './lib/theme';
import { get } from 'svelte/store';

applyTheme(get(theme));

const target = document.getElementById('app');
if (!target) throw new Error('Sanser application root is missing');

mount(App, { target });
