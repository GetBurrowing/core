# Page connections: reading the `page_connect` log line

Operator note for core task `01a2ad34`. The app writes one info log line each
time a page's live connection is accepted, on either transport. The lines
answer one question: how many pages are on long polling instead of the
websocket, and what kind of client they are.

Code: `Platform.Telemetry.PageConnectLog` writes the line;
`apps/platform/assets/js/lib/page_connect.js` sends the three connect params
it reads (`pc_mark`, `pc_n`, `pc_shell`). Nothing is stored: no table, no
metric, no cookie.

## The line

```
page_connect transport=<websocket|longpoll> client=<app|phone|computer> n=<1..999> mark=<12 lowercase hex>
```

The fields always come in this order. `n` and `mark` are each left out when
the page did not send a valid value; the shortest line is
`page_connect transport=websocket client=computer`.

* `transport` is how this connection was made.
* `client` is one of three words:
  * `app`: the page reports that it runs inside the native app's shell. This
    is a self-report by the page. It is good for counting and for nothing
    else; nothing may decide anything on it.
  * `phone`: a phone browser, by its user agent.
  * `computer`: everything else, unknown clients included (scripts, bots,
    an empty user agent). An iPad that asks for desktop pages sends a desktop
    user agent, so it also lands here.
* `n` is 1 plus the number of times this page's connection has opened so
  far. It stops at 999. Two lines with the same mark and the same `n` mean a
  connection reached the server and never opened on the page.
* `mark` is made by the page when it loads, kept in the page's memory only,
  and gone at the next load. It is tied to no person, no sign-in and no
  address. It exists so that one page connecting five times is not read as
  five pages.

## What to keep in mind when reading

* An app page that is still running a script from before this change sends
  none of the three params, so it shows as `client=phone` without `n` and
  without `mark`.
* A line without `mark` comes from a page still running an older script, or
  from a value that failed the server's check. The two commands below skip
  such lines.
* The framework's own connect line (`CONNECTED TO Phoenix.LiveView.Socket`)
  prints the same connect params, so the mark appears there too.
* The shell is read each time the page connects. If the app's bridge is not
  there yet at a page's first connect, that line says `phone` and the page's
  later lines say `app`. The two commands below therefore count each page
  under the client of its LAST line of the day.
* A page open across midnight counts in both days.
* The three params travel in the address of the connection, like all connect
  params, not in the page's address. A proxy in front of the install that logs
  full addresses therefore also logs the mark, next to the visitor's address.
  Leave the query part out of such a log.

## Two commands

Both expect the log with the container runtime's timestamps, so that each
line starts with an ISO date: `<runtime> logs -t <container>`, where
`<runtime>` is `podman` or `docker` and `<container>` is the app's container.
The day is taken from that timestamp, so it is a day in the time zone the
runtime prints (podman prints the host's local time), not necessarily UTC.
A runtime under heavy load can drop log lines; if the numbers matter, compare
the count of `page_connect` lines with the app's own log file.

Pages per transport, one row per day, client and transport with the number of
different pages that connected on that transport at least once (for example
`2026-12-26 app longpoll 2`):

```sh
<runtime> logs -t <container> 2>&1 | awk '/\] page_connect transport=/{d=substr($1,1,10);t=c=m="";for(i=1;i<=NF;i++){split($i,kv,"=");if(kv[1]=="transport")t=kv[2];if(kv[1]=="client")c=kv[2];if(kv[1]=="mark")m=kv[2]}if(m!=""){cl[d,m]=c;seen[d,m,t]=1}}END{for(k in seen){split(k,p,SUBSEP);n[p[1]" "cl[p[1],p[2]]" "p[3]]++}for(k in n)print k,n[k]}' | sort
```

Share of pages whose LAST connect was long polling, one row per day and
client (for example `2026-12-26 app 1 of 2 pages ended on longpoll (50%)`):

```sh
<runtime> logs -t <container> 2>&1 | awk '/\] page_connect transport=/{d=substr($1,1,10);t=c=m="";for(i=1;i<=NF;i++){split($i,kv,"=");if(kv[1]=="transport")t=kv[2];if(kv[1]=="client")c=kv[2];if(kv[1]=="mark")m=kv[2]}if(m!=""){last[d" "m]=t;cl[d" "m]=c}}END{for(k in last){split(k,p," ");g=p[1]" "cl[k];tot[g]++;if(last[k]=="longpoll")lp[g]++}for(g in tot)printf "%s %d of %d pages ended on longpoll (%.0f%%)\n",g,lp[g],tot[g],100*lp[g]/tot[g]}' | sort
```

A page that connected on both transports in one day is in two rows of the
first command and in one row of the second.
