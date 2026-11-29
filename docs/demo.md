# Five-minute demo

A scripted walk through the exchange: an operator runs the market, bots trade, a trader places and cancels orders and sees fills settle, the market halts and resumes, analytics fails without stopping trading, and two bot runs are compared. The times are a guide for presenting it in five minutes.

## Before you start

Do this beforehand. The first build takes a few minutes. A new stack has no market, so the demo turns on the demo seed, which prepares one, before the first start:

```powershell
.\scripts\init-env.ps1
(Get-Content .env) -replace '^MSE_DEMO_SEED=.*', 'MSE_DEMO_SEED=true' | Set-Content .env
docker compose --profile full up -d --build --wait
```

On Linux or macOS, use `./scripts/init-env.sh` and `sed -i 's/^MSE_DEMO_SEED=.*/MSE_DEMO_SEED=true/' .env`, or edit the line in `.env` by hand. The stack starts with a demo market already set up but not yet open: NOVA, ORBT, HELI, QUAD and VELO, the trader funded, and 20 bots ready: 4 market makers, 12 noise and 4 momentum bots. Opening it is the operator's step, below. Without the seed, set the same up by hand on the operator screen first: the five **Starting scenario** instruments, a trader added with cash and shares, and 20 bots from **Create bots**.

The passwords for `operator` and `trader` are `DEV_OPERATOR_PASSWORD` and `DEV_TRADER_PASSWORD` in `.env`. Use two browser windows, one of them private, so both can be signed in at once: the operator in one, the trader in the other. Open <https://127.0.0.1:8443> in both, the same address in each. Open it once before presenting and accept the certificate warning: the stack's own certificate is self-signed unless one was set up as the README describes, and a private window may ask again.

On each user's first sign-in a short tour of their screen opens. Select **Skip tour** to go straight on; **Help** in the top bar has it again, with a page on how the exchange works.

Sign in as `operator` and open the market: in the **Market** panel, leave **Market length** at **Until I close it** and select **Open market**.

Then make one short bot run, so a finished run is there to compare with later. Set **Commands per second** to 10.00 and, under **Run length**, **Duration in minutes** to 2, and select **Start run**. It stops by itself after two minutes: wait until its row in **Recent runs** has an end time and the form offers **Start run** again.

## 0:00 The operator starts the bots

In the operator window, the operator screen is open. The demo operator also trades, so the top bar has a **Trading** and **Operating** switch; this demo stays on **Operating**.

1. Point out the **Market** panel: the market is open, with the time it opened and the last command's sequence number.
2. In **Bot runs**, the counts start at every bot on its strategy: **Market makers** 4, **Noise** 12 and **Momentum** 4. Set **Commands per second** to 20.00 and leave **Run length** at **For a set time**, 60 minutes: the demo stops the run itself, and one left behind ends within the hour.
3. Select **Start run**. The run turns **Running** once the simulator picks it up, and its placed and cancelled counts start to climb.

Say: each bot is an ordinary client with its own token, and the run's seed makes its decisions repeatable.

## 0:40 The trader watches the live market

In the other window, sign in as `trader`. The terminal opens on the first instrument; select **NOVA** in the watchlist.

1. The order book's bids and asks and the recent trades move as the bots trade. The **Price** chart draws candles, topped up with live trades; **Line** and **Area** show the same prices as a line or an area.
2. The header says **Market data: Live** and **Connected**.

Say: the book and tape are public data, streamed by Market Data from Kafka, separately from trading.

## 1:20 A resting order, and a cancel

In the ticket, with **Buy** selected:
1. Enter 10 **Shares** and a **Limit price** a few dollars below the best bid.
2. Select **Buy NOVA**. The ticket says the order is resting, and it appears in **Open orders**.
3. **Available cash** drops by the amount held for it.
4. Select **Cancel** on that row. The order leaves the table and the cash is available again.

Say: the hold, the order and the ledger entries commit in one transaction before the answer comes back; nothing is shown optimistically.

## 2:00 A fill that settles

1. Enter 5 **Shares** and a **Limit price** about a dollar above the best ask, so it reaches past the first ask if that one is small.
2. Select **Buy NOVA**. It takes the cheapest asks first, each at its own price, until all 5 are filled. The ticket says it filled, and the trades appear at the top of the tape.
3. Open **Portfolio**:
   - **Holdings** shows NOVA up by 5 shares, its average cost now between the reference price and what you paid, and its estimated unrealized profit or loss;
   - **Executions** lists the fill, at the price of the order it matched;
   - the summary's **Cash** is lower by what the fill cost.
4. Select **Terminal** and **NOVA** in the watchlist again: the terminal opens on the first instrument.

Say: the private views refresh as soon as the trade commits, through the trader's own stream, and an order is filled at the resting order's price, so a higher limit can't cost more.

## 2:45 Halt and resume

In the operator window, select **Halt trading**.

1. In the trader's terminal, a **Trading halted** badge appears beside the symbol, and the ticket says new orders are paused while open orders can still be cancelled. **Buy NOVA** is disabled.
2. The bots' new orders stop, and the tape goes quiet.

Select **Resume trading**. The badge goes, the ticket accepts orders again, and the bots carry on.

Say: halt and resume are commands like any order, sequenced and audited, and the books keep every resting order's place.

## 3:25 Analytics fails, trading doesn't

In a terminal:

```bash
docker compose stop flink-jobmanager flink-taskmanager
```

Place another order as the trader, priced above the best ask again: it fills as before, and the tape and book stay live. Then start Flink again:

```bash
docker compose up -d --wait flink-jobmanager flink-taskmanager
```

The candles catch up from where they stopped.

Say: Kafka sits after the commit and analytics only reads Kafka, so it can stop without touching trading; it resumes from its checkpoint and counts nothing twice.

## 4:10 Stop the run

In the operator window, select **Stop run**. Once the simulator confirms, the run's row in **Recent runs** gets its end time with the final placed and cancelled counts, the form offers **Start run** again, and the bots' open orders are cancelled.

## 4:25 Compare the runs

1. In **Recent runs**, tick the run just stopped and the short one from before. Follow **Compare 2 runs**.
2. **Compare bot runs** shows the runs side by side. A note at the top says they asked for different rates, so more trading in one may be only its rate. A run just stopped may show **Being worked out…** until its figures are ready.
3. Point out the **Simulator** panel: what each run's simulator reported, with any setting that differs marked **Differs**; here every setting is the same.
4. Under **The market over each run**, select **NOVA**; the **Spread** and **Last price** charts show both runs minute by minute.

Select **Back to bot runs** to return.

Say: each run's figures are worked out once it finishes, from its own window of commands, so runs can be compared after the fact.

## 4:45 Wrap up

Close with what was shown: matching with price-time priority, settlement in one transaction, live public and private streams, operator control, comparable bot runs, and isolated analytics. [architecture.md](architecture.md) explains how; [benchmarks.md](benchmarks.md) has the measured load results, and [runbook.md](runbook.md) the recovery procedures.

## Resetting

To run the demo again from the start, delete the data and start again: the demo market is set up afresh. `-v` deletes the self-signed certificate too, so the browser warns again for the new one.

```bash
docker compose --profile full down -v
docker compose --profile full up -d --wait
```
