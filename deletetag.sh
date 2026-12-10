#!/bin/sh

tag=$1

git push --delete origin $tag
git tag --delete $tag
