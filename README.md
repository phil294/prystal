# Prystal

**P**retty Crystal / Python-like Crystal

This is a small dumb AI-generated wrapper around the programming language [Crystal](https://crystal-lang.org/) and the independent LSP Crystal server [Crystalline](https://github.com/elbywan/crystalline/) with just one single change:

Indentation-based syntax, aka the `end` keyword becomes optional.

Since the Crystal team has [officially decided against adding this feature](https://github.com/crystal-lang/crystal/wiki/FAQ#why-isnt-the-language-indentation-based), even as an optional flag, a fork of the language was the only solution.

## Components

- **prystal**: `crystal build prystal.cr`
- **prystalline**: `cd prystalline; crystal build src/crystalline`

## Usage

`prystal` is to be used like `crystal`, but also offers a custom command preview:

`prystal preview some-file.cr`. Will print the transformed file to stdout.
