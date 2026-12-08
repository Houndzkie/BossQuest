export function subscribe(serverUrl, publishableKey, accessToken, expiresAtUnix, partyId, dotnetRef) {
    const url = new URL(`${serverUrl.replace(/\/$/, "")}/realtime/v1/websocket`);
    url.protocol = url.protocol === "https:" ? "wss:" : "ws:";
    url.searchParams.set("apikey", publishableKey);
    url.searchParams.set("vsn", "1.0.0");

    const topic = `realtime:party-${partyId}`;
    let socket;
    let stopped = false;
    let reference = 0;
    let joinReference = "";
    let joinMessageReference = "";
    let reconnectAttempts = 0;
    let lastFailure = null;
    let heartbeatTimer;
    let joinTimer;
    let reconnectTimer;
    let tokenRefreshTimer;
    let updateTimer;

    function nextReference() {
        reference += 1;
        return String(reference);
    }

    function send(event, payload, messageTopic = topic, joinRef = joinReference) {
        if (socket?.readyState !== WebSocket.OPEN) return;

        const ref = nextReference();
        socket.send(JSON.stringify({
            topic: messageTopic,
            event,
            payload,
            ref,
            join_ref: joinRef || null
        }));
        return ref;
    }

    function notifyStatus(status, detail = null) {
        dotnetRef.invokeMethodAsync("HandleRealtimeStatus", status, detail)
            .catch(error => console.error("Could not update BossQuest realtime status.", error));
    }

    function scheduleTokenRefresh() {
        clearTimeout(tokenRefreshTimer);
        const refreshIn = expiresAtUnix * 1000 - Date.now() - 60_000;
        if (!expiresAtUnix || refreshIn <= 0) {
            refreshAccessToken();
            return;
        }

        tokenRefreshTimer = setTimeout(refreshAccessToken, refreshIn);
    }

    async function refreshAccessToken() {
        if (stopped) return;

        try {
            const session = await dotnetRef.invokeMethodAsync("RefreshRealtimeSession");
            if (!session?.accessToken || !session.expiresAtUnix) {
                lastFailure = "Your session expired. Sign in again to restore live party updates.";
                notifyStatus("error", lastFailure);
                socket?.close();
                return;
            }

            accessToken = session.accessToken;
            expiresAtUnix = session.expiresAtUnix;
            lastFailure = null;
            send("access_token", { access_token: accessToken });
            scheduleTokenRefresh();
        } catch (error) {
            console.error("Could not refresh the BossQuest realtime session.", error);
            lastFailure = "Live party updates could not refresh your session.";
            notifyStatus("error", lastFailure);
            socket?.close();
        }
    }

    function connect() {
        if (stopped) return;

        notifyStatus("connecting");
        socket = new WebSocket(url.toString());

        socket.onopen = () => {
            joinReference = nextReference();
            joinMessageReference = send("phx_join", {
                config: {
                    broadcast: { ack: false, self: false },
                    presence: { enabled: false, key: "" },
                    postgres_changes: [
                        { event: "*", schema: "public", table: "profiles", filter: `party_id=eq.${partyId}` },
                        { event: "*", schema: "public", table: "boss_encounters", filter: `party_id=eq.${partyId}` },
                        { event: "*", schema: "public", table: "combat_logs", filter: `party_id=eq.${partyId}` }
                    ],
                    private: false
                },
                access_token: accessToken
            }, topic, joinReference);

            clearTimeout(joinTimer);
            joinTimer = setTimeout(() => {
                lastFailure = "Supabase did not confirm the party subscription.";
                notifyStatus("error", lastFailure);
                socket.close();
            }, 15_000);

            clearInterval(heartbeatTimer);
            heartbeatTimer = setInterval(() => {
                send("heartbeat", {}, "phoenix", null);
            }, 25_000);
        };

        socket.onmessage = event => {
            let message;
            try {
                message = JSON.parse(event.data);
            } catch (error) {
                console.error("Could not parse a Supabase realtime message.", error);
                return;
            }

            if (message.event === "phx_reply" && message.ref === joinMessageReference) {
                if (message.payload?.status === "ok") {
                    clearTimeout(joinTimer);
                    reconnectAttempts = 0;
                    lastFailure = null;
                    notifyStatus("connected");
                } else {
                    lastFailure = message.payload?.response?.reason ?? "Supabase rejected the party subscription.";
                    notifyStatus("error", lastFailure);
                    socket.close();
                }
                return;
            }

            if (message.event === "phx_error" || message.event === "phx_close") {
                lastFailure = "Supabase closed the party subscription.";
                notifyStatus("error", lastFailure);
                socket.close();
                return;
            }

            if (message.event === "postgres_changes") {
                clearTimeout(updateTimer);
                updateTimer = setTimeout(() => {
                    dotnetRef.invokeMethodAsync("HandleRealtimeUpdate")
                        .catch(error => console.error("Could not refresh BossQuest party data.", error));
                }, 150);
            }
        };

        socket.onerror = () => {
            if (lastFailure) {
                notifyStatus("error", lastFailure);
            } else {
                notifyStatus("reconnecting", "Live party updates disconnected. Reconnecting...");
            }
        };

        socket.onclose = () => {
            clearInterval(heartbeatTimer);
            clearTimeout(joinTimer);
            if (stopped) return;

            if (lastFailure) {
                notifyStatus("error", lastFailure);
            } else {
                notifyStatus("reconnecting", "Live party updates disconnected. Reconnecting...");
            }
            const delay = Math.min(1_000 * (2 ** reconnectAttempts), 30_000);
            reconnectAttempts += 1;
            reconnectTimer = setTimeout(connect, delay);
        };
    }

    scheduleTokenRefresh();
    connect();

    return {
        stop() {
            stopped = true;
            clearInterval(heartbeatTimer);
            clearTimeout(joinTimer);
            clearTimeout(reconnectTimer);
            clearTimeout(tokenRefreshTimer);
            clearTimeout(updateTimer);
            if (socket?.readyState === WebSocket.OPEN) {
                send("phx_leave", {});
            }
            socket?.close();
        }
    };
}
