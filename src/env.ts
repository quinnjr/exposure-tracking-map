import { defineEnvVars } from '@sveltejs/kit/env';

export const variables = defineEnvVars({
  DATABASE_URL: {
    description: 'SQLite file URL. Falls back to file:./dev.db when unset.',
    // Without a schema SvelteKit treats the variable as required and refuses to
    // start. The image is built and smoke-tested with no database, so it stays
    // optional.
    schema: (value: string | undefined) => value
  }
});
