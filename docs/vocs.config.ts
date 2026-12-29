import { defineConfig } from 'vocs/config'

export default defineConfig({
  title: 'Guillotine',
  titleTemplate: '%s · Guillotine',
  description:
    'Guillotine is an Ethereum Virtual Machine written in Zig, with a C ABI for embedding it in other languages.',
  rootDir: '.',
  baseUrl: 'https://guillotine.tevm.sh',
  logoUrl: {
    light: '/logo-light.svg',
    dark: '/logo-dark.svg',
  },
  iconUrl: '/favicon.svg',
  ogImageUrl: 'https://guillotine.tevm.sh/social.png',
  head: (path, { frontmatter }) => ({
    meta: {
      ...(path === '/404' ? { robots: 'noindex' } : {}),
      ...(frontmatter?.title && !frontmatter.title.includes('Guillotine') ? {
        ogTitle: `${frontmatter.title} · Guillotine`,
        twitterTitle: `${frontmatter.title} · Guillotine`,
      } : {}),
      ogImageWidth: '1200',
      ogImageHeight: '630',
      ogImageAlt: 'Guillotine — An embeddable EVM in Zig',
    },
  }),
  font: {
    default: {
      google: 'Inter',
    },
    mono: {
      google: 'JetBrains Mono',
    },
  },
  topNav: [
    { text: 'Docs', link: '/', match: '/' },
    { text: 'Blog', link: '/blog/how-the-fastest-evm-works', match: '/blog' },
    { text: 'Benchmarks', link: 'https://benchmarks.tevm.sh' },
    { text: 'Factory', link: 'https://smithers.sh/evmts/guillotine' },
    { text: 'CI Scorecard', link: 'https://guillotine.tevm.sh/audit.html' },
    { text: 'Wiki', link: 'https://guillotine.tevm.sh/wiki.html' },
    { text: 'GitHub', link: 'https://github.com/evmts/guillotine' },
    {
      text: 'Ecosystem',
      items: [
        { text: 'Tevm', link: 'https://tevm.sh' },
        { text: 'Test', link: 'https://test.tevm.sh' },
        { text: 'Bundler', link: 'https://bundler.tevm.sh' },
        { text: 'CLI', link: 'https://cli.tevm.sh' },
        { text: 'Ethers', link: 'https://ethers.tevm.sh' },
        { text: 'MUD', link: 'https://mud.tevm.sh' },
        { text: 'Examples', link: 'https://examples.tevm.sh' },
        { text: 'Voltaire', link: 'https://voltaire.tevm.sh' },
        { text: 'Guillotine', link: 'https://guillotine.tevm.sh' },
        { text: 'Mini', link: 'https://mini.tevm.sh' },
        { text: 'ZEVM', link: 'https://zevm.sh' },
        { text: 'Stax', link: 'https://stack.tevm.sh' },
        { text: 'Tevm Games', link: 'https://games.tevm.sh' },
      ],
    },
  ],
  sidebar: [
    {
      text: 'Blog',
      items: [
        { text: 'How the fastest EVM works', link: '/blog/how-the-fastest-evm-works' },
      ],
    },
    {
      text: 'Guillotine',
      items: [
        { text: 'Overview', link: '/' },
        { text: 'Installation', link: '/installation' },
        { text: 'Getting started', link: '/getting-started' },
        { text: 'Project status', link: '/status' },
        { text: 'The stack', link: '/stack' },
        { text: 'Changelog', link: '/changelog' },
      ],
    },
    {
      text: 'Concepts',
      items: [
        { text: 'Architecture', link: '/concepts/architecture' },
        { text: 'Three-tier adaptive execution', link: '/concepts/three-tier-execution' },
        { text: 'How the native JIT works', link: '/concepts/native-jit' },
        { text: 'Dispatch', link: '/concepts/dispatch' },
        { text: 'Synthetic opcodes', link: '/concepts/synthetic-opcodes' },
      ],
    },
    {
      text: 'Guides',
      items: [
        { text: 'Embedding Guillotine', link: '/guides/embedding' },
        { text: 'CLI and MCP', link: '/guides/cli-and-mcp' },
        { text: 'Configuring the EVM', link: '/guides/configuration' },
        { text: 'State and journaling', link: '/guides/state' },
        { text: 'Transactions, blocks, and state roots', link: '/guides/transactions-and-state-root' },
        { text: 'Post-quantum & Hegotá (EIP-8141)', link: '/guides/post-quantum' },
        { text: 'Parallel block execution (Block-STM)', link: '/guides/parallel-execution' },
        { text: 'Layer 2 (Base, OP Stack & Arbitrum)', link: '/guides/layer2' },
        { text: 'Multi-chain EVMs (Polygon PoS & profiles)', link: '/guides/multi-chain' },
        { text: 'Tracing and debugging', link: '/guides/tracing' },
        { text: 'Testing and verification', link: '/guides/testing-and-verification' },
        { text: 'Memory safety and audit', link: '/guides/memory-safety' },
        { text: 'TigerStyle and safety guarantees', link: '/guides/tigerstyle' },
        { text: 'Benchmarks and native JIT', link: '/guides/benchmarks-and-jit' },
        { text: 'evm2 stable and nightly on Linux', link: '/guides/evm2-stable-nightly' },
        { text: 'Language bindings', link: '/guides/bindings' },
        { text: 'Foundry, Reth, and guillotine-rs', link: '/guides/foundry-and-reth' },
        { text: 'Smithers Cloud factory', link: '/guides/smithers-factory' },
        { text: 'Publishing and releases', link: '/guides/publishing' },
      ],
    },
    {
      text: 'Reference',
      items: [
        { text: 'Evm', link: '/reference/evm' },
        { text: 'Hardforks and EIPs', link: '/reference/hardforks' },
      ],
    },
    {
      text: 'Contributing',
      items: [{ text: 'Contributing', link: '/contributing' }],
    },
  ],
  editLink: {
    link: 'https://github.com/evmts/guillotine/edit/main/docs/src/pages/:path',
    text: 'Edit this page on GitHub',
  },
  socials: [
    { icon: 'github', link: 'https://github.com/evmts/guillotine' },
    { icon: 'telegram', link: 'https://t.me/+ANThR9bHDLAwMjUx' },
    { icon: 'x', link: 'https://x.com/tevmtools' },
  ],
  theme: {
    accentColor: {
      light: '#0085ff',
      dark: '#00c2ff',
    },
    colorScheme: 'system',
    variables: {
      color: {
        backgroundAccent: {
          light: '#0085ff',
          dark: '#00c2ff',
        },
        backgroundAccentHover: {
          light: '#0074e0',
          dark: '#3bc9db',
        },
        textAccent: {
          light: '#0085ff',
          dark: '#00c2ff',
        },
        link: {
          light: '#0085ff',
          dark: '#00c2ff',
        },
        linkHover: {
          light: '#0074e0',
          dark: '#3bc9db',
        },
      },
    },
  },
  markdown: {
    code: {
      themes: {
        light: 'github-light',
        dark: 'github-dark',
      },
    },
  },
})
