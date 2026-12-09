import { migrateOnLoad } from "./storageMigration";

/*
 * Imported first by `main.tsx`, so it runs before any other module touches storage: `session.ts`
 * signs out a browser idle for 14 days while it is being imported, and must find the account's
 * items where the current layout keeps them.
 */
migrateOnLoad();
