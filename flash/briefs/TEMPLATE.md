# Brief: <one behaviour, in a plain sentence>

## What is wrong

What happens today, where (file and function), and how it was seen. Facts about a real system were read off that system and are written here with the date they were read.

## Decision

What will be done about it. This is decided; do not revisit it.

## Behaviour to build

The behaviour, stated so that it can be checked: given this, then that. Edge cases named one by one.

## Tests

Each test by its exact name, in the file it goes in, with the values it uses and the result it expects.

- `tests/<file>.test.mjs`: "<test name>": given <values>, expects <result>

## Files you may change

- `path/to/file.ts`
- `tests/<file>.test.mjs`

## Read first

- `path/to/the/pattern/to/copy.ts` (why)

## Gates

- `pnpm check`
