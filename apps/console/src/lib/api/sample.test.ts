import { expect, test } from 'bun:test';
import { sample } from './sample.ts';

test('every listed table can be opened, and its rows fit its columns', async () => {
	for (const { name: catalog, schemas } of await sample.catalogs()) {
		for (const { name: schema, tables } of schemas) {
			for (const table of tables) {
				const found = await sample.table({ catalog, schema, table });
				expect(found).not.toBeNull();
				for (const row of found!.sample.rows) expect(row).toHaveLength(found!.columns.length);
			}
		}
	}
});

test('a plain read gives the rows, up to the limit', async () => {
	expect((await sample.run('SELECT * FROM sample.sales.orders')).rows).toHaveLength(6);
	expect((await sample.run('select *\nfrom sample.sales.orders limit 2;')).rows).toHaveLength(2);
	expect((await sample.run('SELECT * FROM sample.sales.orders LIMIT 0')).rows).toHaveLength(0);
});

test('anything else is refused', async () => {
	for (const sql of [
		'',
		'SELECT 1',
		'SELECT * FROM sample.sales.orders WHERE amount > 100',
		'SELECT * FROM sample.sales.orders; DROP TABLE sample.sales.orders'
	]) {
		expect(sample.run(sql)).rejects.toThrow('only answers');
	}
	expect(sample.run('SELECT * FROM sample.sales.nothing')).rejects.toThrow('There is no table');
});
