#!/usr/bin/env perl
use strict;
use warnings;
use Mojolicious::Lite -signatures;

get "/" => sub ($c) {
  $c->render(json => { service => "kikko-mojolicious", status => "ok" });
};

get "/healthz" => sub ($c) {
  $c->render(text => "ok");
};

app->start;
