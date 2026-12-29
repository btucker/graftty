# Ask illustrations

When a picture helps, include `illustration` in the ask. Show **why you need a decision**.
Draw the relevant part of the task, the constraint you discovered and the consequence.
For a comparison, keep the same landmarks and change just the disputed behavior.
Cover the question and choices. Can someone returning to the work explain the pause
from the drawing and background? If the image just repeats the choices, redraw it
or leave it out. Distinguish known facts from proposed behavior and unknowns.

Use `svg` with the wide canvas, size limit and paint tokens described for `icon` in the [Graftty skill](../SKILL.md). Give it a
`description` of at most 300 characters explaining the visual result for people
who cannot see it. Keep the background understandable on its own. Leave the
worktree icon alone. Graftty always offers an answer in the user's own words
below your choices, so omit “Other” from the options.

```json
{"attention":{"kind":"ask","question":"How should people control where a pin lands?","background":"A left drop inserts before A on Mac and after A on mobile. Matching Mac would halve the smallest phone target. We haven’t measured how often people would miss.","options":[{"label":"Keep one target","cost":"Order differs from Mac"},{"label":"Use both halves","cost":"More precise aiming","suggested":true}],"illustration":{"description":"The same left drop puts Task after A on a 72-point tile and before A with two 36-point zones.","svg":"<svg viewBox='0 0 96 64'><g stroke='ink' stroke-width='1'><rect x='3' y='10' width='42' height='13' rx='2' fill='primary-light'/><rect x='3' y='41' width='42' height='13' rx='2' fill='white'/><rect x='3' y='41' width='21' height='13' rx='2' fill='primary-light'/><circle cx='13' cy='16.5' r='4' fill='accent'/><circle cx='13' cy='47.5' r='4' fill='accent'/><path d='M49 16h7m-3-3 3 3-3 3M49 47h7m-3-3 3 3-3 3' fill='none'/></g><path d='M59 10h16v13H59zM77 41h16v13H77z' fill='primary-light'/><path d='M77 10h16v13H77zM59 41h16v13H59z' fill='primary-dark'/><g fill='ink' font-size='5' font-family='Helvetica' font-weight='bold'><text x='3' y='7'>Mobile today</text><text x='3' y='38'>If mobile matched Mac</text><text x='17' y='29'>72 pt</text><text x='7' y='61'>36 pt</text><text x='28' y='61'>36 pt</text><text x='65' y='18'>A</text><text x='83' y='49'>A</text><text x='79' y='18' fill='white'>Task</text><text x='61' y='49' fill='white'>Task</text></g></svg>"}}}
```
