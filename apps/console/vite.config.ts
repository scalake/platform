import adapter from '@sveltejs/adapter-static';
import { sveltekit } from '@sveltejs/kit/vite';
import { defineConfig } from 'vite';

export default defineConfig({
	server: { port: 5174 },
	define: {
		'import.meta.env.PUBLIC_SCALAKE_URL': JSON.stringify(process.env.PUBLIC_SCALAKE_URL ?? '')
	},
	plugins: [
		sveltekit({
			compilerOptions: { runes: true },
			// One page answers every address; the browser does the routing.
			adapter: adapter({ pages: 'dist', assets: 'dist', fallback: 'index.html' })
		})
	]
});
