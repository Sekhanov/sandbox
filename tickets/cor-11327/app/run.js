// Runs one SQL script and saves its results.   node run.js <00..06> [--dir <folder>] [--client <id>] [--fix-date <yyyy-mm-dd>] [--commit]
import fs from 'node:fs';
import path from 'node:path';
import { parseArgs } from 'node:util';
import pg from 'pg';
import { stringify } from 'csv-stringify/sync';

// Per script: database env prefix (as in the services), required options, input files (from earlier scripts),
// output file (all result rows; single: only the value of the first row and column),
// changesData: without --commit the output goes to <name>.dry-run.json; keep: the --commit output is never overwritten.
const SCRIPTS = {
  '00': { db: 'RDS' },
  '01': { db: 'CLIENT_DB', output: 'restrictions.json' },
  '02': { db: 'RDS', inputs: ['restrictions.json'], output: 'security_cid_changes.json' },
  '03': { db: 'DB', required: ['client'], output: 'client_rules.json', single: true },
  '04': { db: 'CLIENT_DB', required: ['fix-date'], inputs: ['client_rules.json', 'restrictions.json', 'security_cid_changes.json'], output: 'candidates.json' },
  '05': { db: 'CLIENT_DB', inputs: ['candidates.json'], output: 'remediation.json', changesData: true, keep: true },
  '06': { db: 'CLIENT_DB', inputs: ['remediation.json'], output: 'rollback.json', changesData: true },
};

process.loadEnvFile(path.join(import.meta.dirname, '.env'));
for (const oid of [1082, 1114]) pg.types.setTypeParser(oid, (v) => v); // date and timestamp as text

const { values: opt, positionals: [name] } = parseArgs({
  allowPositionals: true,
  options: { dir: { type: 'string', default: path.join(import.meta.dirname, '..', 'out') }, client: { type: 'string' }, 'fix-date': { type: 'string' }, commit: { type: 'boolean' } },
});
const script = SCRIPTS[name];
if (!script) {
  console.error('Usage: npm run <00..06> -- [--dir <folder>] [--client <id>] [--fix-date <yyyy-mm-dd>] [--commit]   (default dir: ../out)');
  process.exit(1);
}
const missing = (script.required ?? []).filter((o) => !opt[o]);
if (missing.length) {
  console.error(`Script ${name} needs: ${missing.map((o) => `--${o}`).join(', ')}`);
  process.exit(1);
}

const sqlDir = path.join(import.meta.dirname, '..');
const sqlFile = fs.readdirSync(sqlDir).find((f) => f.startsWith(`${name}_`));
const csv = (r) => stringify(r.rows, { header: true, columns: r.fields.map((f) => f.name), cast: { boolean: String, object: JSON.stringify } });
// JSON files are in <dir>/missed_restriction/<name>.json; SQL reads each as session setting missed_restriction.<name>.
const NS = 'missed_restriction';
const jsonDir = path.join(opt.dir, NS);
fs.mkdirSync(jsonDir, { recursive: true });
fs.mkdirSync(path.join(opt.dir, 'steps'), { recursive: true });

// Read with current_setting(); nothing is created in the DB. Read before connecting, so a missing file fails at once.
const settings = [['client_id', opt.client], ['fix_date', opt['fix-date']],
  ...(script.inputs ?? []).map((f) => [path.parse(f).name, fs.readFileSync(path.join(jsonDir, f), 'utf8')])];

// The kept output is the only record of what was changed (06 needs it): check it before anything is committed.
const dryRun = script.changesData && !opt.commit;
const outputFile = script.output && path.join(jsonDir, dryRun ? script.output.replace('.json', '.dry-run.json') : script.output);
if (script.keep && opt.commit && fs.existsSync(outputFile)) {
  console.error(`${outputFile} exists: it is needed to undo an earlier commit. Move it away first.`);
  process.exit(1);
}

const env = (key) => process.env[`${script.db}_${key}`];
const db = new pg.Client({ host: env('HOST'), port: env('PORT'), database: env('DATABASE') ?? env('NAME'), user: env('USERNAME'), password: env('PASSWORD') });
await db.connect();
try {
  for (const [key, value] of settings) {
    if (value !== undefined) await db.query('SELECT set_config($1, $2, false)', [`${NS}.${key}`, value]);
  }

  // Run the whole script. --commit turns the final dry-run ROLLBACK into COMMIT.
  const sql = fs.readFileSync(path.join(sqlDir, sqlFile), 'utf8');
  const results = [].concat(await db.query(opt.commit ? sql.replace(/ROLLBACK;\s*$/, 'COMMIT;') : sql)).filter((r) => r.fields.length);

  // Print and save each result; the last one is also the output file.
  results.forEach((r, i) => {
    const file = path.join(opt.dir, 'steps', `${name}.${i + 1}.csv`);
    fs.writeFileSync(file, csv(r));
    console.log(`\n${file}: ${r.rows.length} rows`);
    console.table(r.rows.slice(0, 20));
  });
  const last = results.at(-1);
  if (script.single && !last?.rows.length) throw new Error(`Script ${name} returned no row`); // e.g. unknown client
  if (outputFile && last) {
    const data = script.single ? Object.values(last.rows[0])[0] : last.rows;
    fs.writeFileSync(outputFile, JSON.stringify(data, null, 2), { flag: script.keep && opt.commit ? 'wx' : 'w' });
    console.log(`\nSaved ${outputFile}`);
  }
} finally {
  await db.end();
}
