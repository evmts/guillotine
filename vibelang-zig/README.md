# VibeLang Zig pilot for guillotine

The [manifest](../vibelang-zig.json) describes 6 regions on [the baseline](https://github.com/evmts/guillotine/tree/8a381f4327dc637f32b4b25f9dcdc1f007b53bdc). Each declaration expands into the existing Zig at the specified lines. This is an opt-in experiment. The ordinary build still uses the tracked Zig directly.

## Reproduce

Use Python 3.9+ and a checkout of [VibeLang Zig at 41eb0f7f](https://github.com/smithersai/vibelang-zig/tree/41eb0f7f1dfc2427eae6dc1be5583203c5cd0396). Access to the toolkit is required. Set `KIT` to that checkout and run these commands at the root of this project.

```sh
export PYTHONPATH="$KIT"
python3 -m vibelang_zig check vibelang-zig.json
python3 -m vibelang_zig recover vibelang-zig.json
python3 -m vibelang_zig render vibelang-zig.json src/instructions/handlers_comparison.zig | cmp - src/instructions/handlers_comparison.zig
(cd "$KIT" && npm ci --ignore-scripts)
python3 -m vibelang_zig measure vibelang-zig.json | node "$KIT/count.cjs"
```

## Evidence

- `src/instructions/handlers_comparison.zig` passed Zig 0.17.1 `ast-check`.

Both forward and reverse passes reproduced the sampled code byte for byte. A repeat pass gave the same declarations. The checks cover syntax and generation. Run the normal project tests before switching a build to generated code.

| o200k_base tokens | Raw | Without source comments |
| --- | ---: | ---: |
| Original regions | 726 | 726 |
| Unique declaration files | 30 | 30 |
| Project manifest | 419 | 419 |

The authored input including the manifest uses **277 fewer tokens**. Counts use js-tiktoken 1.0.21. They exclude these notes, tooling, prompts and generated output. Checking both representations into this branch increases repository size.

## Checks and next test

- Forms with uniqueness checks — handler.
- Reference checks — No cross-form links declared.

Check opcode and function pairs against opcode metadata, then exercise each comparison against the reference interpreter. The pilot covers the ABI prefix and before hook. Handler bodies remain handwritten.

To roll back the experiment, remove `vibelang-zig.json` and this pilot directory. No project build changes are needed.
