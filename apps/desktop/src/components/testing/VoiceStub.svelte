<script lang="ts">
  let { kind, sharingId, sessionId }: { kind: string; sharingId?: string; sessionId?: string } = $props();
</script>
<p data-testid="voice-stub">{kind} {sharingId} {sessionId}</p>
