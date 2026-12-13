const ionic = require('@ionic/eslint-config/recommended');

module.exports = [
  {
    ignores: [
      '**/build/**',
      '**/dist/**',
      // ESLint 8 skipped dot-directories by itself (.build, .swiftpm, .claude, .gradle)
      '**/.*/**',
      // the old lint script passed --ext ts, which flat config ignores
      '**/*.js',
      '**/*.mjs',
      '**/*.cjs',
    ],
  },
  ...ionic,
];
