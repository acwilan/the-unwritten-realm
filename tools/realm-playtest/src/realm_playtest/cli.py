"""Command-line interface for realm-playtest."""

from __future__ import annotations

import argparse
import asyncio
import sys
import uuid
from datetime import datetime, timezone

from .orchestrator import Orchestrator, RunConfig, review


def _build_run_parser(subparsers: argparse._SubParsersAction) -> None:
    parser = subparsers.add_parser("run", help="run an autonomous playtest campaign")
    parser.add_argument("--campaign", default="bell-beneath-the-inn")
    parser.add_argument("--dm-provider", default="deterministic",
                        choices=["foundation-models", "deterministic"])
    parser.add_argument("--dm-fallback", default=None, choices=["deterministic"])
    parser.add_argument("--player-provider", default="scripted", choices=["ollama", "scripted", "laya"])
    parser.add_argument("--model", default=None, help="player agent model name (Ollama)")
    parser.add_argument("--critic-provider", default="rule-based", choices=["rule-based", "ollama"])
    parser.add_argument("--critic-model", default=None)
    parser.add_argument("--ollama-url", default=None)
    parser.add_argument("--players", default="explorer,roleplayer",
                        help="comma-separated persona ids")
    parser.add_argument("--persona-dir", default=None)
    parser.add_argument("--language", default="en")
    parser.add_argument("--difficulty", default="easy", choices=["easy", "difficult"])
    parser.add_argument("--max-turns", type=int, default=40)
    parser.add_argument("--max-duration", type=float, default=None,
                        help="maximum wall-clock duration in seconds")
    parser.add_argument("--output", default="./reports/")
    parser.add_argument("--host-executable", default="realm-host")
    parser.add_argument("--player-executable", default="realm-player")
    parser.add_argument("--host-url", default=None,
                        help="connect to an existing management API instead of launching one")
    parser.add_argument("--token-file", default=None)
    parser.add_argument("--data-dir", default=None)
    parser.add_argument("--include-host-diagnostics", action="store_true")
    parser.add_argument("--log-content", action="store_true")
    parser.add_argument("--host-verbosity", default="normal",
                        choices=["quiet", "normal", "verbose"])
    parser.add_argument("--player-timeout", type=float, default=60.0)
    parser.add_argument("--provider-timeout", type=float, default=120.0)
    parser.add_argument("--provider-retries", type=int, default=3)
    parser.add_argument("--context-limit", type=int, default=12_000)
    parser.add_argument("--no-progress-turns", type=int, default=12)
    parser.add_argument("--max-consecutive-failures", type=int, default=5)
    parser.add_argument("--max-reject-retries", type=int, default=2)
    parser.add_argument("--checkpoint-every", type=int, default=10)
    parser.add_argument("--run-id", default=None)
    parser.set_defaults(func=_run_command)


def _build_review_parser(subparsers: argparse._SubParsersAction) -> None:
    parser = subparsers.add_parser("review", help="evaluate an existing transcript")
    parser.add_argument("run_dir")
    parser.add_argument("--critic", default="rule-based", choices=["rule-based", "ollama"])
    parser.add_argument("--critic-model", default=None)
    parser.add_argument("--ollama-url", default=None)
    parser.add_argument("--provider-timeout", type=float, default=120.0)
    parser.add_argument("--provider-retries", type=int, default=3)
    parser.add_argument("--context-limit", type=int, default=12_000)
    parser.set_defaults(func=_review_command)


def _build_storyboard_parser(subparsers: argparse._SubParsersAction) -> None:
    parser = subparsers.add_parser("storyboard", help="render a run as a storyboard")
    parser.add_argument("run_dir")
    parser.set_defaults(func=_storyboard_command)


def _run_command(args: argparse.Namespace) -> int:
    players = [p.strip() for p in args.players.split(",") if p.strip()]
    if not players:
        print("error: --players must list at least one persona id", file=sys.stderr)
        return 2
    run_id = args.run_id or f"{datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S')}-{uuid.uuid4().hex[:6]}"
    config = RunConfig(
        run_id=run_id,
        campaign=args.campaign,
        dm_provider=args.dm_provider,
        dm_fallback=args.dm_fallback,
        player_provider=args.player_provider,
        model=args.model,
        critic_provider=args.critic_provider,
        critic_model=args.critic_model,
        ollama_url=args.ollama_url,
        players=players,
        language=args.language,
        difficulty=args.difficulty,
        max_turns=args.max_turns,
        max_duration=args.max_duration,
        output=args.output,
        host_executable=args.host_executable,
        player_executable=args.player_executable,
        host_url=args.host_url,
        token_file=args.token_file,
        data_dir=args.data_dir,
        persona_dir=args.persona_dir,
        include_host_diagnostics=args.include_host_diagnostics,
        log_content=args.log_content,
        host_verbosity=args.host_verbosity,
        player_timeout=args.player_timeout,
        provider_timeout=args.provider_timeout,
        provider_retries=args.provider_retries,
        context_limit=args.context_limit,
        no_progress_turns=args.no_progress_turns,
        max_consecutive_failures=args.max_consecutive_failures,
        max_reject_retries=args.max_reject_retries,
        checkpoint_every=args.checkpoint_every,
    )
    result = asyncio.run(Orchestrator(config).run())
    print(f"run {result['run_id']} terminated: {result['termination']} "
          f"({result['committed_turns']} committed turns)")
    print(f"report: {result['run_dir']}/report.md")
    return 0 if result["ok"] else 1


def _review_command(args: argparse.Namespace) -> int:
    result = asyncio.run(review(
        args.run_dir,
        critic=args.critic,
        critic_model=args.critic_model,
        ollama_url=args.ollama_url,
        timeout=args.provider_timeout,
        retries=args.provider_retries,
        context_limit=args.context_limit,
    ))
    print(f"reviewed {result['run_dir']}: {result['findings']} findings")
    print(f"report: {result['run_dir']}/report.md")
    return 0


def _storyboard_command(args: argparse.Namespace) -> int:
    from pathlib import Path

    from .report import load_run, render_storyboard

    run_dir = Path(args.run_dir)
    text = render_storyboard(load_run(run_dir))
    (run_dir / "storyboard.md").write_text(text, encoding="utf-8")
    print(text)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="realm-playtest",
                                     description="Autonomous AI playtesting for The Unwritten Realm")
    subparsers = parser.add_subparsers(dest="command", required=True)
    _build_run_parser(subparsers)
    _build_review_parser(subparsers)
    _build_storyboard_parser(subparsers)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())