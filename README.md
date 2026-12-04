# 007 – Zéro, zéro, sept

Jeu de récré en version web : solo contre IA (facile, moyen, extrême), à deux sur le même écran, duel en ligne entre amis (même code), et mode classé avec Elo, pièces et boutique.

- Duel en ligne : PeerJS (MIT, https://peerjs.com) met les deux joueurs en relation ; les coups passent ensuite directement entre les navigateurs, chiffrés (engagement puis révélation).
- Classé : compte anonyme lié au navigateur, recherche d adversaire, Elo, pièces, bonus et classement gérés côté serveur (Supabase). Le script est dans `sql/ranked.sql` ; le site n a accès qu aux fonctions publiques, jamais aux tables.
