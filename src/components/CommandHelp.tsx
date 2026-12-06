import { C, MONO } from '../theme';

/** The app cannot know how it was installed, so a command is always shown in both forms. */
export const dockerCommand = (args: string) => `docker compose exec app python -m this_is_you ${args}`;
export const devCommand = (args: string) => `npm run backend -- ${args}`;
export const DOCKER_NOTE = 'Run it in the folder that holds compose.yaml, with sudo if your account needs it. docs/deployment.md shows the full command.';

/** One command, both ways. With `start`, it is how the service is started instead. `args` are the words after the program name, such as "set-passphrase". */
export function CommandHelp({ args, start }: { args: string; start?: boolean }) {
  const code = { fontFamily: MONO, fontSize: '0.95em', overflowWrap: 'anywhere' as const };
  return (
    <span style={{ display: 'block', margin: '6px 0', color: C.ink2 }}>
      In the Docker install: <code style={code}>{start ? 'docker compose up -d' : dockerCommand(args)}</code>. {DOCKER_NOTE}
      <br />
      In a development checkout: <code style={code}>{start ? 'npm run backend' : devCommand(args)}</code>
    </span>
  );
}
