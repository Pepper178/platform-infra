:root {
  --ink: #16211c; --muted: #54635b; --page: #f1f4f2; --card: #ffffff; --line: #d5ddd8;
  --band: #14211b; --band-ink: #eef4f0; --band-muted: #a9bab0; --chili: #e2442f; --lift: 0 10px 24px -14px rgb(20 33 27 / .45);
}
@media (prefers-color-scheme: dark) {
  :root {
    --ink: #e8efea; --muted: #9fb0a6; --page: #0e1512; --card: #17211c; --line: #2a3831;
    --band: #0a100d; --lift: 0 10px 24px -12px rgb(0 0 0 / .8);
  }
}
* { box-sizing: border-box; }
body { margin: 0; background: var(--page); color: var(--ink); font: 1rem/1.5 system-ui, "Segoe UI", Roboto, sans-serif; }
.wrap { max-width: 72rem; margin-inline: auto; padding-inline: clamp(1rem, 4vw, 2.5rem); }
.sr { position: absolute; width: 1px; height: 1px; overflow: hidden; clip-path: inset(50%); white-space: nowrap; }
h1, h2, h3, p, ol, dl, dd { margin: 0; }

/* header: a dark band with scattered peppercorns */
header {
  color: var(--band-ink); padding-block: clamp(2.25rem, 6vw, 4rem) 2rem; border-bottom: 3px solid var(--chili);
  background:
    radial-gradient(circle at 18px 26px, rgb(255 255 255 / .07) 2px, transparent 2.6px) 0 0 / 74px 62px,
    radial-gradient(circle at 52px 12px, rgb(255 255 255 / .05) 1.4px, transparent 2px) 0 0 / 97px 83px,
    radial-gradient(circle at 30px 60px, rgb(226 68 47 / .30) 1.8px, transparent 2.4px) 0 0 / 211px 157px,
    var(--band);
}
h1 { font-size: clamp(2rem, 5vw, 3.1rem); line-height: 1.08; letter-spacing: -.025em; font-weight: 750; text-wrap: balance; }
.intro { margin-top: .75rem; max-width: 46ch; color: var(--band-muted); font-size: 1.0625rem; }
.flow { list-style: none; padding: 0; margin-top: 2.25rem; display: flex; flex-wrap: wrap; gap: .75rem 2.25rem; }
.flow li { position: relative; display: grid; font-size: .9375rem; line-height: 1.35; }
.flow li + li::before { content: "→"; position: absolute; left: -1.6rem; top: 0; color: var(--chili); }
.flow b { font-weight: 650; }
.flow span { color: var(--band-muted); font-size: .8125rem; }

main { padding-block: 2.25rem 1rem; display: grid; gap: 2.5rem; }
h2 { font-size: 1.1875rem; font-weight: 700; letter-spacing: -.01em; margin-bottom: .875rem; }
.cards { display: grid; grid-template-columns: repeat(auto-fill, minmax(min(100%, 19rem), 1fr)); gap: 1rem; }
.card {
  --brand: var(--ink); position: relative; display: grid; grid-template-columns: 3rem 1fr; column-gap: 1rem; align-content: start;
  padding: 1.25rem; color: inherit; text-decoration: none; background: var(--card);
  border: 1px solid var(--line); border-radius: 14px; transition: border-color .15s, box-shadow .15s, transform .15s;
}
.logo {
  grid-row: 1 / span 2; width: 3rem; height: 3rem; border-radius: 11px; display: grid; place-items: center; color: var(--brand);
  background: color-mix(in srgb, var(--brand) 13%, var(--card));
}
.logo svg { width: 1.625rem; height: 1.625rem; fill: currentColor; display: block; }
h3 { font-size: 1.0625rem; line-height: 1.3; font-weight: 680; padding-right: 1.25rem; }
.card > p { color: var(--muted); font-size: .9375rem; margin-top: .15rem; }
.card > .access { grid-column: 1 / -1; margin-top: 1rem; padding-top: .7rem; border-top: 1px solid var(--line); font-size: .8125rem; align-self: end; }
a.card::after { content: "↗"; position: absolute; top: 1.05rem; right: 1.15rem; color: var(--muted); transition: color .15s; }
a.card:hover { border-color: var(--brand); box-shadow: var(--lift); transform: translateY(-2px); }
a.card:hover::after { color: var(--brand); }
a.card:focus-visible { outline: 3px solid var(--brand); outline-offset: 3px; }
.card dl { grid-column: 1 / -1; margin-top: 1rem; display: grid; gap: .3rem; font-size: .875rem; }
.card dl div { display: grid; grid-template-columns: 5.5rem 1fr; }
.card dt { color: var(--muted); }
.card dd { font-family: ui-monospace, "Cascadia Mono", Menlo, Consolas, monospace; font-size: .8125rem; line-height: 1.6; overflow-wrap: anywhere; user-select: all; }
/* a card with facts takes the whole row: facts beside the text, stacked on small screens */
.wide { grid-column: 1 / -1; }
@media (min-width: 52rem) {
  .wide { grid-template-columns: 3rem minmax(0, 1fr) auto; grid-template-rows: auto 1fr; }
  .card.wide dl { grid-column: 3; grid-row: 1 / span 2; margin: 0 0 0 2rem; }
}
@media (max-width: 51.99rem) {
  .flow { display: grid; gap: .4rem; }
  .flow li { grid-template-columns: 8.5rem 1fr; align-items: baseline; }
  .flow li + li::before { content: none; }
}
footer { padding-block: 1.5rem 3rem; color: var(--muted); font-size: .875rem; }
footer p { max-width: 70ch; }
@media (prefers-reduced-motion: reduce) { .card, .card::after { transition: none; } a.card:hover { transform: none; } }

/* brand colours (values `color`); lighter on a dark background */
{{- range $s, $section := .Values.sections }}{{ range $c, $card := $section.cards }}
.c{{ $s }}-{{ $c }} { --brand: {{ $card.color }}; }
{{- end }}{{ end }}
@media (prefers-color-scheme: dark) {
{{- range $s, $section := .Values.sections }}{{ range $c, $card := $section.cards }}
  .c{{ $s }}-{{ $c }} { --brand: color-mix(in srgb, {{ $card.color }} 68%, white); }
{{- end }}{{ end }}
}
