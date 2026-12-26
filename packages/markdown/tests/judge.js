// Renders documents with commonmark.js, for interop.py. Raw HTML is left out.
import { HtmlRenderer, Parser } from 'commonmark';

const documents = JSON.parse(await Bun.stdin.text());
const pages = documents.map((text) => {
	const tree = new Parser().parse(text);
	const walker = tree.walker();
	for (let event = walker.next(); event; event = walker.next()) {
		if (event.node.type.startsWith('html_')) event.node.literal = '';
	}
	return new HtmlRenderer().render(tree);
});
console.log(JSON.stringify(pages));
