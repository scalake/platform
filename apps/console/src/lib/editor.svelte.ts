import { api, type Result } from './api/index.ts';

/** The tabs of the SQL editor. They live here so that they outlast a visit to another page. */
export class Tab {
	title: string;
	sql = $state('');
	running = $state(false);
	result = $state.raw<Result | null>(null);
	error = $state<string | null>(null);
	view = $state<'rows' | 'chart'>('rows');

	constructor(title: string, sql = '') {
		this.title = title;
		this.sql = sql;
	}

	async run() {
		if (this.running) return;
		this.running = true;
		this.result = null;
		this.error = null;
		try {
			this.result = await api.run(this.sql);
		} catch (error) {
			this.error = error instanceof Error ? error.message : String(error);
		} finally {
			this.running = false;
		}
	}
}

class Editor {
	#count = 1;
	tabs = $state.raw([new Tab('Query 1')]);
	current = $state.raw(this.tabs[0]);

	/** Uses the current tab when it is still empty. */
	open(sql = ''): Tab {
		if (!this.current.sql.trim() && this.tabs.includes(this.current)) {
			this.current.sql = sql;
			return this.current;
		}
		const tab = new Tab(`Query ${++this.#count}`, sql);
		this.tabs = [...this.tabs, tab];
		this.current = tab;
		return tab;
	}

	close(tab: Tab) {
		const at = this.tabs.indexOf(tab);
		this.tabs = this.tabs.filter((other) => other !== tab);
		if (!this.tabs.length) this.open();
		else if (this.current === tab) this.current = this.tabs[Math.min(at, this.tabs.length - 1)];
	}
}

export const editor = new Editor();
