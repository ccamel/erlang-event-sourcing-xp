const libraryScopes = [
  'contract', 'kernel', 'runtime', 'runtime_wasm', 'projection', 'store',
  'store_ets', 'store_file', 'store_mnesia', 'store_postgres',
];
const types = ['feat', 'fix', 'perf', 'refactor', 'test', 'docs', 'style', 'build', 'ci', 'chore'];
const exampleTypes = types.filter((type) => type !== 'feat');
const scopeTypes = {
  ...Object.fromEntries(libraryScopes.map((scope) => [scope, types])),
  xp: exampleTypes,
  demo: exampleTypes,
  bench: ['test', 'build', 'docs'],
  readme: ['docs'],
  deps: ['build'],
  'deps-dev': ['build'],
  docker: ['build', 'chore'],
  just: ['build', 'chore'],
  nix: ['build', 'chore'],
  workflow: ['ci', 'build'],
  dependabot: ['ci', 'build'],
  project: ['build', 'ci', 'chore', 'docs', 'refactor', 'fix', 'test'],
  script: ['build', 'ci', 'chore', 'docs', 'refactor', 'fix', 'test'],
  skills: ['chore', 'docs', 'fix', 'test'],
  commitlint: ['build', 'ci', 'chore', 'docs', 'fix', 'test'],
  release: ['chore', 'build', 'ci', 'fix'],
};

export default {
  parserPreset: {
    parserOpts: {
      headerPattern: /^(\w*)(?:\(([^)]*)\))?!?: (.*)$/,
      headerCorrespondence: ['type', 'scope', 'subject'],
    },
  },
  plugins: [{
    rules: {
      'scope-type': ({ type, scope }) => [
        Object.hasOwn(scopeTypes, scope) && scopeTypes[scope].includes(type),
        `type ${type} is not permitted for scope ${scope}`,
      ],
      'breaking-change-consistency': ({ header, footer }) => {
        const marked = /^[a-z]+\([^)]+\)!: /.test(header ?? '');
        const documented = /^BREAKING CHANGE: \S/m.test(footer ?? '');
        return [
          marked === documented,
          'breaking changes require both ! and a BREAKING CHANGE: footer',
        ];
      },
    },
  }],
  rules: {
    'type-enum': [2, 'always', types],
    'type-empty': [2, 'never'],
    'type-case': [2, 'always', 'lower-case'],
    'scope-empty': [2, 'never'],
    'scope-enum': [2, 'always', Object.keys(scopeTypes)],
    'scope-case': [2, 'always', 'lower-case'],
    'scope-type': [2, 'always'],
    'breaking-change-consistency': [2, 'always'],
    'subject-empty': [2, 'never'],
    'subject-full-stop': [2, 'never', '.'],
    'header-max-length': [2, 'always', 100],
    'body-leading-blank': [1, 'always'],
    'footer-leading-blank': [1, 'always'],
  },
};
