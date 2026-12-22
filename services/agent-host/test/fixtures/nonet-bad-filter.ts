// nonet.ts with a filter the kernel refuses: must return, never start the program.
import { execBlocked } from "../../src/nonet.ts";
console.log(execBlocked(process.argv.slice(2), {}, Buffer.alloc(8, 0xff)));
process.exit(125);
