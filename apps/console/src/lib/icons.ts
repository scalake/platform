/** Line icons on a 16 by 16 grid. */
export const icons = {
	home: 'M2 7.5 8 2.5l6 5M3.5 6.5v7h9v-7M6.5 13.5v-4h3v4',
	folder: 'M1.5 3.5h4.5l1.5 2h7v8h-13z',
	catalog: 'M2.5 4c0-1 2.5-2 5.5-2s5.5 1 5.5 2-2.5 2-5.5 2-5.5-1-5.5-2v8c0 1 2.5 2 5.5 2s5.5-1 5.5-2V4M2.5 8c0 1 2.5 2 5.5 2s5.5-1 5.5-2',
	jobs: 'M2 4h5M2 12h5M9.5 2v4l3.5-2zM9.5 10v4l3.5-2z',
	compute: 'M2 2.5h12v4.5H2zM2 9h12v4.5H2zM4.5 4.75h1M4.5 11.25h1',
	sql: 'M1.5 2.5h13v11h-13zM4 6l2 2-2 2M8 10.5h3.5',
	queries: 'M3.5 1.5h6l3 3v10h-9zM6 7.5h4M6 10.5h4',
	dashboards: 'M2 2h5v6H2zM9 2h5v3.5H9zM9 8h5v6H9zM2 10.5h5V14H2z',
	history: 'M8 2a6 6 0 1 1-5.5 3.5M2 2.5v3.5h3.5M8 5v3.5l2.5 1.5',
	ingestion: 'M8 1.5v8M5 6.5l3 3 3-3M2 10.5v3.5h12v-3.5',
	pipelines: 'M1.5 6h4v4h-4zM10.5 1.5h4v4h-4zM10.5 10.5h4v4h-4zM5.5 8H8M10.5 3.5H8v9h2.5',
	experiments: 'M6 1.5h4M6.5 1.5v5L2.5 14h11l-4-7.5v-5M4.5 10.5h7',
	models: 'M8 1.5 14 5v6l-6 3.5L2 11V5zM2 5l6 3.5L14 5M8 8.5v6',
	search: 'M7 2a5 5 0 1 0 0 10A5 5 0 0 0 7 2M10.5 10.5l4 4',
	plus: 'M8 2.5v11M2.5 8h11',
	close: 'M4 4l8 8M12 4l-8 8',
	menu: 'M2 4h12M2 8h12M2 12h12',
	play: 'M4.5 2.5v11l8.5-5.5z',
	check: 'M3 8.5 6.5 12 13 4.5',
	clock: 'M8 2a6 6 0 1 0 0 12A6 6 0 0 0 8 2M8 5v3l2 1.5',
	pause: 'M5.5 3v10M10.5 3v10',
	notebook: 'M3.5 1.5h9v13h-9zM6 1.5v13M8 5h2.5M8 8h2.5',
	theme: 'M8 2a6 6 0 1 0 0 12A6 6 0 0 0 8 2v12',
	table: 'M2 2.5h12v11H2zM2 6h12M6.5 6v7.5',
	chevron: 'M6 3.5 10.5 8 6 12.5'
};

export type IconName = keyof typeof icons;
