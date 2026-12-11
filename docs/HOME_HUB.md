# Home Hub (Home Assistant)

Home Assistant runs as the `homeassistant` service in `docker-compose.yml`. Its
job is to be the single place household alerts come from: one daily digest of
things that need attention, plus a short list of urgent alerts that fire right
away.

It does not depend on the QuailSync server and the server does not depend on it.

## Facts

| Item | Value |
|---|---|
| UI | `http://quailsync:8123` or `http://100.109.222.48:8123` over Tailscale |
| Config directory | `/home/gwetherholt/homeassistant` on the Pi (outside the repo) |
| Image | `ghcr.io/home-assistant/home-assistant:stable` |
| Memory | Budget about 1 GB. Check `free -h` before the first start. |

Other ports in use on the Pi: 3000/3443 (QuailSync), 3001 (Grafana), 3002
(GroundTruth), 9090 and 9091 (Prometheus). 8123 is free.

## First start

```bash
free -h
cd ~/QuailSyncV2 && ~/deploy.sh
sudo docker compose up -d homeassistant
sudo docker compose logs -f homeassistant
```

Open the UI and create the owner account. Set the location and time zone when
asked.

## Devices

1. Install HACS (the community integration store) using the container
   instructions on https://hacs.xyz.
2. In HACS, add the PETLIBRO integration (`jjjonesjr33/petlibro`). Read its wiki
   notes on account setup first. The recommended pattern is to share devices
   from the main Petlibro account to a second account and sign Home Assistant in
   with that one, so the phone app stays logged in.
3. Covered by that integration: Luma Smart Litter Box (PLLB001) and Granary
   Smart Feeder (PLAF103 v2).
4. Not covered: the two feeders in the Petlibro Lite app. Those are Tuya
   devices and would need re-pairing in the Smart Life app. Deferred.
5. Optional: add the MQTT integration pointed at the existing Mosquitto broker
   to bring in GroundTruth readings.

## Notification rules (to build once entities exist)

- Daily digest: one automation at a fixed time that lists only items needing
  action. Sends nothing when everything is fine.
- Urgent, immediate: feeder empty or jammed, missed feeding, litter box fault,
  device offline for more than 30 minutes.
- Phone: turn off notifications for both Petlibro apps so the hub is the only
  source.

The exact entity names are not known until the integration is installed, so the
automations are written after step 2.

## Backup

`/home/gwetherholt/homeassistant` is not covered by the existing backup
scripts. Add it to the nightly rsync once the setup is worth keeping.
