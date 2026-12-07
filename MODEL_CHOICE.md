

## Choosing the model for the next iteration

This iteration runs on `{{CUR}}`. The next one can run on any of: {{MODELS}} (listed cheapest first; default `{{DEFAULT}}`). Before you finish, decide which fits the next step in `## Next steps`:
- A cheaper model for mechanical steps whose method is already settled: re-running a check, fixing a compile error whose cause is known, routine status checks, tidying notes.
- The strongest model for design, anything needing new ideas, checking that statements are faithful to a source, and anything a cheaper iteration already failed at.
- When unsure, the default.

To choose a non-default model, write {{WORKDIR}}/NEXT_MODEL with the model name on the first line and a one-sentence reason on the second. To use the default, don't create the file. Record your choice in the iteration log line.
