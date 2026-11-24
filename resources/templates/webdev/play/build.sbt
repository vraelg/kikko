name := "kikko-play-app"
version := "0.1.0"
scalaVersion := "3.3.5"

lazy val root = (project in file(".")).enablePlugins(PlayScala)

libraryDependencies += guice
