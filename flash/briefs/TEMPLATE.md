# Brief: <one behaviour, in a plain sentence>

One behaviour per brief, a few files, under about 1200 words. A brief that needs more is two briefs.

## What is wrong

What happens today, where (file and function), and how it was seen. Every claim about the code carries the file and line it was read from today: a brief that describes code that is not there costs a whole round. Facts about a real system were read off that system and are written here with the date they were read.

## Decision

What will be done about it. This is decided; do not revisit it.

## Behaviour to build

The behaviour, stated so that it can be checked: given this, then that. Edge cases named one by one. Every value is a number or a named constant, never "a little" or "subtle": a vague word comes back as a guess.

## Tests

Each test by its exact name, in the file it goes in, with the values it uses and the result it expects. A change you can only judge by eye is written as something measurable (a size, a colour value, a count), and the brief says who will look at the screen afterwards.

- `tests/<file>.test.mjs`: "<test name>": given <values>, expects <result>

## Files you may change

Every file the change must reach, including an existing test that pins a value this change moves. A file missing from this list is the most common reason a round comes back BLOCKED.

- `path/to/file.ts`
- `tests/<file>.test.mjs`

## Read first

- `path/to/the/pattern/to/copy.ts` (why)

## Gates

The exact commands. If a gate already fails on the untouched tree, name the failing test here so it is not proven again each round; otherwise write "no known failures".

- `pnpm check`
