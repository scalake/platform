<script lang="ts" module>
	export const isNumber = (type: string) =>
		/^(TINY|SMALL|BIG|HUGE)?INT|^(DECIMAL|FLOAT|DOUBLE|REAL)/.test(type);
</script>

<script lang="ts">
	import type { Result } from './api/index.ts';

	let { result, label }: { result: Result; label: string } = $props();
</script>

<!-- A region that scrolls must be reachable with the keyboard -->
<!-- svelte-ignore a11y_no_noninteractive_tabindex -->
<div class="scroll" role="region" aria-label={label} tabindex="0">
	<table>
		<thead>
			<tr>
				<th class="index" scope="col"><span class="hidden">Row</span></th>
				{#each result.columns as column (column.name)}
					<th scope="col">{column.name} <span class="type">{column.type}</span></th>
				{/each}
			</tr>
		</thead>
		<tbody>
			{#each result.rows as row, r (r)}
				<tr>
					<td class="index">{r + 1}</td>
					{#each row as value, c (c)}
						<td class={{ number: isNumber(result.columns[c].type), null: value === null }}>
							{value === null ? 'null' : String(value)}
						</td>
					{/each}
				</tr>
			{/each}
		</tbody>
	</table>
</div>

<style>
	.scroll {
		overflow: auto;
		max-width: 100%;
	}

	table {
		font: 400 0.8125rem/1.4 var(--mono);
		white-space: nowrap;
	}

	th {
		position: sticky;
		top: 0;
		background: var(--sunken);
		font-weight: 600;
	}

	th,
	td {
		border-right: 1px solid var(--rule);
	}

	.type {
		margin-left: 0.4rem;
		color: var(--soft);
		font-size: 0.6875rem;
		font-weight: 400;
	}

	.index {
		color: var(--soft);
		text-align: right;
	}

	.number {
		text-align: right;
	}

	.null {
		color: var(--soft);
		font-style: italic;
	}
</style>
