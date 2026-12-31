import { defineConfig } from 'astro/config'
import starlight from '@astrojs/starlight'
import shiki from './src/grammar.mjs'

export default defineConfig({
  site: 'https://ks250206.github.io',
  base: process.env.SHIKI_BASE || '/',
  trailingSlash: 'always',
  integrations: [
    starlight({
      title: 'Sekisho',
      description: 'michi で OIDC ログイン・Cookie セッション・操作権限判定を組み合わせる Shiki 用認証・認可ライブラリ Sekisho（関所）の公式ガイド',
      locales: { root: { label: '日本語', lang: 'ja' } },
      favicon: '/mark.svg',
      logo: { src: './public/mark.svg', alt: '' },
      social: [{ icon: 'github', label: 'GitHub', href: 'https://github.com/ks250206/sekisho' }],
      customCss: ['./src/styles/theme.css'],
      expressiveCode: { shiki: { langs: [shiki] } },
      sidebar: [
        {
          label: 'ガイド',
          items: [
            'guide/start',
            'guide/oidc',
            'guide/sessions',
            'guide/authorization',
          ],
        },
        {
          label: 'リファレンス',
          items: [
            'reference/api',
          ],
        },
      ],
    }),
  ],
})
