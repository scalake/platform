"""Compares with the CommonMark examples, markdown-it-py and ruamel.yaml."""

import ctypes
import io
import json
import random
import re
import subprocess
import sys
import tempfile
import time
import urllib.request
from concurrent.futures import ProcessPoolExecutor
from html.parser import HTMLParser
from pathlib import Path

from markdown_it import MarkdownIt
from markdown_it.common import html_re
from ruamel.yaml import YAML
from ruamel.yaml.error import YAMLError

SPEC = Path.home() / ".cache/scalake/commonmark-0.31.2.json"
PACKAGE = Path(__file__).parent.parent
suffix = "dylib" if sys.platform == "darwin" else "so"
lib = ctypes.CDLL(str(PACKAGE / f"zig-out/lib/libinterop.{suffix}"))
# Comments as they are since CommonMark 0.31
sys.modules["markdown_it.rules_inline.html_inline"].HTML_TAG_RE = re.compile("^(?:" + "|".join([html_re.open_tag, html_re.close_tag, "<!-->|<!--->|<!--[\\s\\S]*?-->", html_re.processing, html_re.declaration, html_re.cdata]) + ")")
reference = MarkdownIt("commonmark", {"maxNesting": 500})


def backticks(state, silent):
    """Theirs remembers too much: it misses the code in "[`a` `"."""
    opening = re.compile("`+").match(state.src, state.pos, state.posMax)
    if not opening:
        return False
    end = opening.end()
    for closing in re.compile("`+").finditer(state.src, end, state.posMax):
        if len(closing[0]) == len(opening[0]):
            if not silent:
                text = state.src[end : closing.start()].replace("\n", " ")
                if text.strip(" ") and text[0] == text[-1] == " ":
                    text = text[1:-1]
                state.push("code_inline", "code", 0).content = text
            state.pos = closing.end()
            return True
    if not silent:
        state.pending += opening[0]
    state.pos = end
    return True


reference.inline.ruler.at("backticks", backticks)


def call(function, source):
    data, size = ctypes.c_void_p(), ctypes.c_size_t()
    function(source, ctypes.c_size_t(len(source)), ctypes.byref(data), ctypes.byref(size))
    try:
        return json.loads(ctypes.string_at(data, size.value), object_pairs_hook=unique)
    finally:
        lib.free(data, size)


def unique(pairs):
    # Kept for later: the table source refuses such front matter
    return dict(pairs) if len(dict(pairs)) == len(pairs) else {"twice": pairs}


class Outline(HTMLParser):
    """Headings, links and code blocks of a rendered document."""

    def __init__(self, text):
        super().__init__(convert_charrefs=True)
        self.headings, self.links, self.code = [], [], []
        self.open, self.in_pre = [], False
        self.feed(text)
        self.close()

    def handle_starttag(self, tag, attributes):
        attributes = dict(attributes)
        if re.fullmatch("h[1-6]", tag):
            self.headings.append([int(tag[1]), ""])
            self.open.append(self.headings[-1])
        elif tag == "a":
            self.links.append([attributes["href"], attributes.get("title") or "", False, ""])
            self.open.append(self.links[-1])
        elif tag == "img":
            self.handle_data(attributes["alt"])
            self.links.append([attributes["src"], attributes.get("title") or "", True, attributes["alt"]])
        elif tag == "pre":
            self.in_pre = True
        elif tag == "code" and self.in_pre:
            language = attributes.get("class") or ""
            self.code.append([language.removeprefix("language-"), ""])
            self.open.append(self.code[-1])

    handle_startendtag = handle_starttag

    def handle_endtag(self, tag):
        if re.fullmatch("h[1-6]|a", tag) or (tag == "code" and self.in_pre):
            self.open.pop()
        if tag == "pre":
            self.in_pre = False

    def handle_data(self, text):
        for element in self.open:
            element[-1] += text


def spaced(text):
    return text.replace("\n", " ")


def expected(tokens):
    """From the tokens of markdown-it, whose raw HTML must not count."""
    todo = list(tokens)
    while todo:
        token = todo.pop()
        todo += token.children or []
        if token.type in ("html_block", "html_inline"):
            token.content = ""
        # Its descriptions of images leave these out otherwise, commonmark.js does not
        if token.type == "text_special":
            token.type = "text"
        if token.type == "image":
            for child in token.children or []:
                child.type = {"code_inline": "text", "hardbreak": "softbreak"}.get(child.type, child.type)
    return outline(reference.renderer.render(tokens, reference.options, {}))


def outline(html):
    page = Outline(html)
    return [[n, spaced(t)] for n, t in page.headings], [[u, t, i, spaced(s)] for u, t, i, s in page.links], page.code


def ours(source):
    document = call(lib.parse, source)
    return (
        [[h["level"], h["text"]] for h in document["headings"]],
        [[reference.normalizeLink(l["url"]), l["title"], l["is_image"], l["text"]] for l in document["links"]],
        [[c["language"], c["code"]] for c in document["code"]],
    ), document


def differs(a, b):
    """The list has no order for an image in a link, and markdown-it-py also
    strips and splits at spaces that are none for CommonMark."""
    if any("\xa0" in info for info, _ in a[2] + b[2]):
        a, b = ([*t[:2], [[None, c] for _, c in t[2]]] for t in (a, b))
    order = lambda t: ([[n, x.strip()] for n, x in t[0]], sorted(t[1]), [[x, c] for x, c in t[2]])
    return order(a) != order(b)


# Links are where markup would have made them; the examples write raw HTML too
RAW = re.compile(r"</?(a|img|h[1-6]|pre|code|script|style|textarea|title)\b|<[!?]", re.I)


def check_examples():
    if not SPEC.exists():
        SPEC.parent.mkdir(parents=True, exist_ok=True)
        with urllib.request.urlopen("https://spec.commonmark.org/0.31.2/spec.json", timeout=60) as response:
            SPEC.write_bytes(response.read())
    examples, wrong, raw = json.loads(SPEC.read_text()), [], 0
    assert len(examples) == 652
    for e in examples:
        source = e["markdown"].encode()
        got = ours(source)[0]
        if RAW.search(e["markdown"]):
            # The page cannot tell raw tags from ours, so the tokens decide
            raw += 1
            want = expected(reference.parse(e["markdown"]))
        else:
            page = Outline(e["html"])
            want = [[n, spaced(t)] for n, t in page.headings], [[u, t, i, spaced(s)] for u, t, i, s in page.links], page.code
        if differs(got, want):
            wrong.append((e["example"], e["markdown"], got, want))
    for w in wrong[:12]:
        print("EXAMPLE", *w, sep="\n  ")
    print(f"CommonMark 0.31.2: {652 - len(wrong)} of 652 examples ({raw} with raw tags, against markdown-it-py)")
    return len(wrong)


PIECES = ["\n", "\n", "\n", "\n\n", " ", "  ", "    ", "\t", "> ", "- ", "* ", "1. ", "2) ", "+ ", "# ", "## ", " #", "```", "~~~", "````", "---", "===", "***", "* * *", "*", "**", "_", "__", "`", "``", "[", "]", "](", ")", "(", "![", "[a]", "[a]: /u", "[b]: <v w> 'x'", "](/x \"t\")", "<", ">", "<http://a.b?c=d>", "<x@y.zz>", "<div>", "</div>", "<!--", "-->", "<b c='d'>", "<?", "?>", "&amp;", "&copy;", "&#35;", "&", "\\", "\\*", "\\[", "a", "b", "word", "é", "ß", "€", "“", "\u00a0", '"', "'", ":", "!", "x y", "=", "-"]


def markdown_round(seed):
    rng = random.Random(seed)
    text = "".join(rng.choice(PIECES) for _ in range(rng.choice([5, 15, 60, 200]))) + "\n"
    # Both references take a no-break space at the end of a line for a space
    text = re.sub(r"\xa0(?=\s*\n)", "\xa0.", text)
    tokens = reference.parse(text)
    want = expected(tokens)
    got, document = ours(text.encode())
    if differs(got, want):
        # markdown-it-py has quirks. The reference implementation decides, but
        # its URLs are escaped by other rules
        run = subprocess.run(["bun", PACKAGE / "tests/judge.js"], input=json.dumps([text]), capture_output=True, text=True, check=True)
        headings, links, code = outline(json.loads(run.stdout)[0])
        judged = headings, [[reference.normalizeLink(url), *rest] for url, *rest in links], code
        assert not differs(got, judged), (text, got, want, judged)
        return 1
    lines = lambda kind: [t.map[0] + 1 for t in tokens if t.type in kind]
    # markdown-it counts link definitions before a heading to it
    if "]:" not in text:
        assert [h["line"] for h in document["headings"]] == lines(["heading_open"]), text
    assert [c["line"] for c in document["code"]] == lines(["fence", "code_block"]), text


# Front matter


def words(rng):
    """Text that looks like something else to YAML, or has to be quoted."""
    return rng.choice(["a", "two words", "é ß", "no", "1.10.2", "x: y", "a #b", "#c", "- d", "it's", 'say "x"', "", " lead", "trail ", "line\nbreak", "a\n\nb\n", "\ttab", "true", "null", "12", "0x1F", "007", "1e3", "2024-01-01", "http://a.b/c#d", "[z]", "{y}", "a, b", "*", "&x", "!t", "%", "@", "`", "?", "-", ":", "~", "long words " * 12, "back\\slash", "\x01"])


def random_data(rng, depth=0):
    kind = rng.randrange(9 if depth < 3 else 6)
    if kind < 3:
        return words(rng)
    if kind == 3:
        return rng.choice([None, True, False])
    if kind == 4:
        return rng.randint(-(10**6), 10**12)
    if kind == 5:
        return rng.choice([0.5, -1.25, 1e30, 3.0, 1e-7])
    if kind < 8:
        return [random_data(rng, depth + 1) for _ in range(rng.randrange(4))]
    return {words(rng) if rng.random() < 0.3 else f"k{i}": random_data(rng, depth + 1) for i in range(rng.randrange(4))}


def dumped_round(seed):
    """Whatever ruamel.yaml writes must be read, with equal values."""
    rng = random.Random(seed)
    data = {f"key {i}": random_data(rng) for i in range(rng.randint(1, 5))}
    writer = YAML(typ="safe", pure=True)
    writer.default_flow_style = rng.choice([True, False, None])
    writer.width = rng.choice([20, 80, 4096])
    writer.allow_unicode = rng.random() < 0.5
    writer.map_indent, writer.sequence_indent, writer.sequence_dash_offset = rng.choice([(2, 2, 0), (2, 4, 2), (4, 4, 2)])
    text = io.StringIO()
    writer.dump(data, text)
    text = text.getvalue()
    got = call(lib.yaml, text.encode())
    if isinstance(got, list) and "? " in text and "supported" in got[1]:
        return  # keys that are too long or have several lines
    assert got == data, (text, got, data)


YAML_PIECES = ["\n", "\n", "\n", "\n  ", "\n    ", " ", "  ", "a", "b", "c d", "a: ", "b: ", "\nc: ", "\nd:", "\n- ", "- ", "\n  - ", "'", '"', "[", "]", "{", "}", ", ", ",", "|", ">", "|-", ">+", ">2", " # x", "#", "\\n", "\\", "1", "2.5", "true", "null", "~", ": ", ":", "x:y"]


def plain_yaml(value):
    """As JSON would have it, with the types of our front matter."""
    if isinstance(value, dict):
        return {k if isinstance(k, str) else None: plain_yaml(v) for k, v in value.items()}
    if isinstance(value, list):
        return [plain_yaml(v) for v in value]
    return value


def broken_yaml_round(seed):
    """What we accept, ruamel.yaml must read in the same way. We may refuse
    more, but not what is made of simple lines."""
    rng = random.Random(seed)
    text = rng.choice(["a: ", "a:", ""]) + "".join(rng.choice(YAML_PIECES) for _ in range(rng.choice([4, 10, 25])))
    got = call(lib.yaml, text.encode())
    if isinstance(got, list) or "'twice': [" in str(got):
        return 0
    try:
        want = YAML(typ="safe", pure=True).load(text)
    except (YAMLError, ValueError, TypeError, AttributeError, KeyError) as error:
        # It takes a `#` in block text for a comment here
        if "more indented follow up line" in str(error) and "#" in text:
            return 0
        raise AssertionError((text, got, f"{type(error).__name__}: {error}"))
    want = plain_yaml({} if want is None else want)
    if has_odd_key(want):
        return 0
    # Numbers with leading zeros are text for us
    if re.search(r"(?<![\d.])[+-]?0\d", text) or re.search(r"[12]\d*_", text):
        return 0
    assert got == want, (text, got, want)
    return 1


def has_odd_key(value):
    """A key that is a number or null in YAML has the same text for us."""
    if isinstance(value, dict):
        return None in value or any(map(has_odd_key, value.values()))
    return isinstance(value, list) and any(map(has_odd_key, value))


# Size


def check_slow_inputs():
    """Each of these takes a careless parser quadratic time or worse."""
    n = 50_000
    inputs = {
        "brackets": "[" * n, "closing brackets": "]" * n, "nested links": "[" * n + "a" + "](b)" * n, "images": "![" * n, "link starts": "[a](" * n, "long urls": "[a](b" * n, "angle urls": "[a](<b" * n,
        "titles": '[a](b "' * n, "stars": "*a_ " * n, "strong": "a**b" + "c* " * n, "mixed": "*_ " * n, "many stars": "*" * n + "a" + "*" * n, "ticks": "".join("e" + "`" * i for i in range(400)), "tick pairs": "`a``" * n,
        "comments": "a <!--" * n, "instructions": "a <?" * n, "declarations": "a <!A" * n, "cdata": "a <![CDATA[" * n, "tags": "<a " * n, "attributes": "<a" + " b" * n, "quoted attributes": "<a b='" * n,
        "quotes": "> " * n + "a", "quote lines": ("> " * 100 + "a\n") * 500, "lists": "- " * n + "a", "list lines": "".join("  " * i + "- a\n" for i in range(400)), "definitions": "".join(f"[{i}]: u\n" for i in range(n)), "open definitions": "[a]: u\n" * n + "[" * n,
        "labels": "[a\\" * n, "entities": "&" * n, "entity names": "&a;" * n, "hashes": "# " + "#" * n + " a", "rules": "* " * n + "a", "fences": "```\n" * n, "html": "<div>\n" * n, "spaces": "a" + " " * n + "\n" + " " * n + "b", "references": "[a][b]" * n + "\n\n[b]: c",
    }
    slowest = max((timed(lib.parse, text), name) for name, text in inputs.items())
    fronts = {"flow": "a: " + "[" * n, "keys": "".join(f"k{i}: 1\n" for i in range(n)), "dashes": "a:\n" + "- " * n, "open quote": "a: '" + "x\n" * n, "colons": "a: " + "b:" * n, "blank": "a: |\n" + "\n" * n, "folds": "a: x\n" + "  y\n" * n, "quotes": "a: \"" + "\\n" * n, "commas": "a: [" + "'x'," * n + "]", "spaces": "a: b" + " \n" * n, "deep": "".join(" " * i + "k:\n" for i in range(300))}
    slowest = max(slowest, max((timed(lib.yaml, text), name) for name, text in fronts.items()))
    print(f"slow inputs: {len(inputs) + len(fronts)}, at most {slowest[0]:.2f} s ({slowest[1]})")
    return slowest[0] > 1


def timed(function, text):
    start = time.perf_counter()
    call(function, text.encode())
    return time.perf_counter() - start


def write_folder(job):
    folder, first = Path(job[0]) / f"docs/{job[1] // 1000:03}", job[1]
    folder.mkdir(parents=True)
    size = 0
    for i in range(first, first + 1000):
        body = f"# Note {i}\n\nSee [the next](./{i + 1}.md) and ![it](x.png).\n\n```sh\nrun {i}\n```\n\n" + "Some more words. " * (i % 100)
        size += len(body)
        (folder / f"{i}.md").write_text(f"---\nnumber: {i}\ntitle: 'Note {i}'\ntags: [a, b{i % 7}]\nday: 2024-01-{i % 28 + 1:02}\n---\n{body}")
        if i % 1000 == 0:
            (folder / "skip.txt").write_text("# no")
    return size


def check_many_files(pool):
    n = 100_000
    with tempfile.TemporaryDirectory() as folder:
        body = sum(pool.map(write_folder, [(folder, i) for i in range(0, n, 1000)]))
        peaks = {}
        for pattern, batch, count in (("docs/00[0-9]/*.md", 500, 10_000), ("docs/**", 500, n), ("docs/**", 100, n)):
            data, size = ctypes.c_void_p(), ctypes.c_size_t()
            start = time.perf_counter()
            lib.scan(folder.encode(), pattern.encode(), ctypes.c_size_t(batch), ctypes.byref(data), ctypes.byref(size))
            seconds = time.perf_counter() - start
            got = json.loads(ctypes.string_at(data, size.value))
            assert isinstance(got, dict), got
            assert got["rows"] == count and got["errors"] == 0 and got["number_sum"] == count * (count - 1) // 2, got
            assert got["elements"] == [count, 2 * count, count], got
            assert count < n or got["body"] == body, (got, body)
            assert got["types"][1:5] == ["int64", "string", "list", "date"], got
            peaks[count, batch] = got["peak"]
            print(f"{count} files in batches of {batch}: {seconds:.1f} s, {got['peak'] / 1e6:.1f} MB at most, {got['peak_open'] / 1e6:.1f} MB to find the types")
    # Ten times the files must not take more memory, smaller batches less
    return peaks[n, 500] > 1.1 * peaks[n // 10, 500] or peaks[n, 100] > 0.7 * peaks[n, 500]


def attempt(job):
    name, seeds = job
    failures = []
    for seed in seeds:
        try:
            globals()[name](seed)
        except Exception as error:
            failures.append((len(str(error)), f"{name} {seed}: {type(error).__name__} {str(error)[:900]}"))
    return failures


def main():
    fuzzing = subprocess.Popen([PACKAGE / "zig-out/bin/fuzz", "10"])
    failed = check_examples() + check_slow_inputs()
    with ProcessPoolExecutor() as pool:
        for name, count in (("markdown_round", 30_000), ("dumped_round", 6_000), ("broken_yaml_round", 30_000)):
            failures = sorted(f for fs in pool.map(attempt, [(name, range(i, i + 250)) for i in range(0, count, 250)]) for f in fs)
            print(*(f[1] for f in failures[:8]), sep="\n")
            print(f"{name}: {count} rounds, {len(failures)} failures")
            failed += len(failures)
        failed += check_many_files(pool)
    sys.exit(bool(failed or fuzzing.wait()))


if __name__ == "__main__":
    main()
