// ESLint for GJS (GNOME Shell's JavaScript): ES modules, plus the globals the Shell provides.
// CI runs: npx eslint@9 -c linux/gnome-extension/eslint.config.mjs linux/gnome-extension
import js from '@eslint/js';

export default [
    js.configs.recommended,
    {
        files: ['**/*.js'],
        languageOptions: {
            ecmaVersion: 2022,
            sourceType: 'module',
            globals: {
                global: 'readonly', log: 'readonly', logError: 'readonly', print: 'readonly', printerr: 'readonly',
                console: 'readonly', imports: 'readonly',
            },
        },
        rules: {
            'no-unused-vars': ['error', {argsIgnorePattern: '^_', caughtErrors: 'none'}],
            'no-empty': ['error', {allowEmptyCatch: true}],
            'prefer-const': 'error',
            eqeqeq: ['error', 'smart'],
        },
    },
];
