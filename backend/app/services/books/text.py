import re
import unicodedata

BOOK_FORMATS = {"epub": 3, "azw3": 2, "mobi": 1, "pdf": 0}


def book_norm(s: str) -> str:
    s = s.casefold().translate(str.maketrans({"ä": "ae", "ö": "oe", "ü": "ue", "ß": "ss", "\u0098": "", "\u009c": ""}))
    s = "".join(c for c in unicodedata.normalize("NFKD", s) if not unicodedata.combining(c))
    return " ".join(re.sub(r"[^a-z0-9]", " ", s).split())


def last_name(author: str) -> str:
    return author.split(",", 1)[0].strip() if "," in author else author.split()[-1] if author.split() else ""


_ARTICLES = set("der die das den dem des ein eine einer the a an".split())
# What release names and EPUB titles carry next to the title: formats, languages, editions, upload marks.
_NOISE = set(
    "epub epubz azw3 azw mobi pdf kf8 ebook ebooks ebuch buch book books retail repack proper yenc nzb rar par2 zip "
    "kb mb gb german deutsch ger de english englisch eng en french francais spanish espanol italian italiano dutch "
    "polish russian multi by von from vom roman novel thriller krimi science fiction scifi fantasy edition ausgabe "
    "anniversary jubilaeumsausgabe deluxe special illustrated illustriert neuausgabe neuuebersetzung uebersetzung "
    "ungekuerzt unabridged revised classics official kindle calibre isbn v1 v2 v3 v4 v5".split()
)


def is_same_title(title: str, name: str, authors: list[str], known: str = "") -> bool:
    """Whether a release name or EPUB title that contains the title means that book, not a sequel ("Dune Messiah").

    One part of the name, between dashes and outside brackets, has to be the title and nothing more. `known` is
    text about the book (subtitle, series, publisher) that may stand next to it. Titles with several words of
    their own are rarely part of another title and keep the looser comparison.
    """
    wanted = [w for w in book_norm(title).split() if w not in _ARTICLES] or book_norm(title).split()
    if len(wanted) > 1:
        return True
    ignored = (_NOISE | _ARTICLES | set(book_norm(" ".join([*authors, known])).split())) - set(wanted)

    def words(part: str) -> list[str]:
        # Years, ISBNs, sizes, "40th" and a first volume say nothing; another number is a later volume.
        part = re.sub(r"\b\d+(?:[.,]\d+)?\s*[kmg]i?b\b", " ", part, flags=re.IGNORECASE)
        return [
            w
            for w in book_norm(part).split()
            if w in wanted or not (w in ignored or re.fullmatch(r"0*[01]|\d{4,}x?|\d+(?:st|nd|rd|th)", w))
        ]

    def parts(text: str) -> list[list[str]]:
        # Scene names end in the group: "Frank.Herbert.Dune.German.EPUB-GROUP".
        text = re.sub(
            r"(?<=[^\s-])-(\w+)\s*$", lambda m: m[0] if set(book_norm(m[1]).split()) & set(wanted) else "", text
        )
        return [w for part in re.split(r"[\s_][-–—|]+[\s_]", text) if (w := words(part))]

    outside = parts(re.sub(r"\([^()]*\)|\[[^\[\]]*\]|\{[^{}]*\}", " ", name))
    return wanted in (outside or parts(re.sub(r"[()\[\]{}]", " ", name)))


def author_sort(authors: list[str]) -> str:
    if not authors:
        return ""
    author = authors[0].strip()
    if "," in author:
        return author
    words = author.split()
    return f"{words[-1]}, {' '.join(words[:-1])}" if len(words) > 1 else author


def work_key(title: str, authors: list[str]) -> str:
    return f"{book_norm(last_name(authors[0]) if authors else '')}:{book_norm(title)}"[:256]


_SPOKEN_BY = re.compile(r"\s*[-–:]\s*(?:gesprochen|gelesen|erzählt|read|narrated) (?:von|by)\b.*$", re.IGNORECASE)


def clean_audible_title(s: str) -> str:
    s = _SPOKEN_BY.sub("", s)
    words = (
        "hörbuch",
        "hörbücher",
        "hörspiel",
        "ungekürzt",
        "gekürzt",
        "lesung",
        "besetzung",
        "audiobook",
        "unabridged",
        "abridged",
        "dramatized",
        "dramatised",
    )
    output = []
    start = 0
    depth = 0
    for index, char in enumerate(s):
        if char == "(":
            if depth == 0:
                output.append(s[start:index])
                start = index
            depth += 1
        elif char == ")" and depth:
            depth -= 1
            if depth == 0:
                group = s[start : index + 1]
                if not any(word in group.casefold() for word in words):
                    output.append(group)
                start = index + 1
    output.append(s[start:])
    return " ".join("".join(output).split())


def safe_name(s: str, max_len: int = 120) -> str:
    s = "".join("_" if c in '/\\:*?"<>|' or unicodedata.category(c) == "Cc" else c for c in s)
    return " ".join(s.split()).strip(". ")[:max_len] or "Unbekannt"


def relpath_for(title: str, authors: list[str], ext: str) -> str:
    name = safe_name(title)
    return f"{safe_name(authors[0] if authors else 'Unbekannt')}/{name}/{name}.{ext}"


def isbn13(value: str) -> str | None:
    value = re.sub(r"^urn:isbn:", "", value.strip(), flags=re.IGNORECASE)
    value = re.sub(r"[-\s]", "", value).upper()
    if len(value) == 10 and re.fullmatch(r"\d{9}[\dX]", value):
        if sum((10 - i) * (10 if c == "X" else int(c)) for i, c in enumerate(value)) % 11:
            return None
        value = "978" + value[:9]
        value += str(-sum(int(c) * (1 if i % 2 == 0 else 3) for i, c in enumerate(value)) % 10)
    if len(value) == 13 and value.isascii() and value.isdigit():
        if sum(int(c) * (1 if i % 2 == 0 else 3) for i, c in enumerate(value)) % 10 == 0:
            return value
    return None
