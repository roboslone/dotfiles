#!/bin/bash

cd
ln -s .config/dotfiles/zsh/zshrc ~/.zshrc
ln -s .config/dotfiles/vim/vimrc ~/.vimrc

if [ ! -d ~/.fzf ]; then
  git clone --depth 1 https://github.com/junegunn/fzf.git ~/.fzf
  ~/.fzf/install
fi
