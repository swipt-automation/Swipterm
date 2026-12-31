package main

import (
	"context"
	"log"
	"os"
	"os/signal"
	"strings"
	"syscall"
)

func main() {
	if len(os.Args) < 2 {
		log.Fatal("usage: ci version | build_nightly | upload_nightly | publish_nightly | draft_release | package [ipa] [tipa] [deb] | package_debug <ipa | deb> <products> | metadata | next_project_version <marketing version> | publish_testflight <marketing version> <project version> [release notes]")
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	switch os.Args[1] {
	case "version":
		if err := printVersion(ctx); err != nil {
			log.Fatal(err)
		}
	case "build_nightly":
		if err := buildNightly(ctx); err != nil {
			log.Fatal(err)
		}
	case "upload_nightly":
		if err := uploadNightly(ctx); err != nil {
			log.Fatal(err)
		}
	case "publish_nightly":
		if err := publishNightly(ctx, nightlyPlan{
			Source:      os.Getenv("GITHUB_SHA"),
			AppChanged:  os.Getenv("APP_CHANGED") == "true",
			PreviousTag: os.Getenv("PREVIOUS_TAG"),
		}); err != nil {
			log.Fatal(err)
		}
	case "draft_release":
		if err := draftRelease(ctx); err != nil {
			log.Fatal(err)
		}
	case "package":
		packageArtifacts(os.Args[2:])
	case "package_debug":
		if len(os.Args) != 4 {
			log.Fatal("usage: ci package_debug <ipa | deb> <products>")
		}
		if err := packageDebug(os.Args[2], os.Args[3]); err != nil {
			log.Fatal(err)
		}
	case "metadata":
		writeMetadata(os.Getenv("BUILD_COMMIT"))
	case "next_project_version":
		if len(os.Args) < 3 {
			log.Fatal("usage: ci next_project_version <marketing version>")
		}
		printNextProjectVersion(ctx, os.Args[2])
	case "publish_testflight":
		if len(os.Args) < 4 {
			log.Fatal("usage: ci publish_testflight <marketing version> <project version> [release notes]")
		}
		publishTestflight(ctx, os.Args[2], os.Args[3], strings.Join(os.Args[4:], " "))
	default:
		log.Fatal("unknown command: ", os.Args[1])
	}
}
